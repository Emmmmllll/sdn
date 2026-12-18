# some-data-notation (SDN)

A data notation with references, expressions and imports. This repo builds the
library, CLI (`sdn`), formatter and (later) language server in Zig 0.17.

`test.sdn` is the showcase file and must always reflect the current syntax.

## Language spec (decisions so far)

### Document
- A document is either an **object body** (fields without surrounding braces)
  or a **list** written as `[ ... ]`.
- `//!` doc comments describe the document, `///` doc comments describe the
  following field, `//` is a plain comment.

### Objects and lists
- Object: `{ name: value, ... }`. `name{ ... }` is shorthand for `name: { ... }`
  and is preferred. There is **no** `name[ ... ]` shorthand; write `name: [ ... ]`.
- Object fields are separated by a comma or a newline. A comma after the last
  field tells the formatter to keep the object multi-line (zig fmt style);
  without it, the formatter may collapse the object onto one line.
- List: `[ a, b, c ]`. Items are **always** separated by commas.
- `{}` is always an object, `[]` is always a list.

### Names and `use`
- A name is `abc` or `@"any name"` (like Zig). `@"..."` can hold any
  characters except `"` and newlines, has no escapes and can't be empty.
  Keywords can be used as names this way (`@"if": 1`). Works for fields,
  `use` names, paths, enum literals (`.@"x y"`) and references (`$@"a-b".c`).
- References (`a.b.c`) resolve **from the root**, not relative to the current object.
- Exception: names bound with `use` are visible directly, but only inside the
  object that declares them and its children. Root-level `use` is visible everywhere.
  A `use` name that collides with a root field is an error.
- `use` bindings are private: they don't appear in the evaluated object.
  - `use std` imports a module.
  - `use math: std.math` binds a name to an expression.
  - `use util{ ... }` binds a private object.
- To expose a `use` binding as a public field, write `x: use x`. `use <path>`
  is therefore also an expression. `x: x` works too when `x` is already bound
  by a `use` in scope, since `use` names are looked up before root fields.

### Strings
- Three kinds:
  - `"..."`: single line, escapes and references.
  - `\\` lines: multi-line like Zig (consecutive lines joined with `\n`),
    escapes and references. `"` needs no escape.
  - `#\\` lines: raw multi-line. No escapes, no interpolation.
    `\\` and `#\\` lines don't mix within one string.
- Escapes: `\\ \" \$ \n \r \t \xNN \u{NNNN}` (e.g. `\x00`).
- `$a.b.c` interpolates a reference (a name plus field accesses, no other
  expressions). A `.` is part of the path only if a name follows it, so
  `"$a.b."` references `a.b`.
- `#` ends a reference explicitly and is dropped: `"$a#.b"` references `a`
  followed by the text `.b`. A literal `#` right after a reference is written
  `$a##`. The LSP highlights the dropped `#` and warns about a useless one
  (`"$a#"`, `#` at the end of the string or line).
- Strings, numbers and booleans can always be interpolated. Other values only if
  their type implements a formatter.

### Numbers and units
- `42`, `1.5`, `1e3`, `0xff`, `0o17`, `0b101`, `1_000`.
- A unit is written directly after a decimal number: `69pt`. The unit may
  contain only letters. It is valid only if a `use` binding of that name, of
  literal type, is in scope (e.g. `use pt: std.units.pt`).

### Expressions
- Literals: numbers, strings, `true`, `false`, `null`, enum literals `.name`.
- Null and boolean operators are Zig's: `orelse`, `and`, `or`, `!`.
  Unwrapping (`.?`) is undecided.
- Operators by increasing precedence: `orelse`, `or`, `and`, comparison
  (`== != < <= > >=`), `+ -`, `* / %`, prefix `! -`, postfix
  (`.field`, `f(args)`, `f{ object }`, `x[index]`).
- `f{ ... }` is shorthand for `f({ ... })`.
- `if (cond) a else b`. Both branches are required.
- `switch (x) { .a, .b => v, else => v }`. The subject is in parentheses.
- Inits (like Zig's decl literals): `.name`, `.name(args)` and
  `.name{ ... }` resolve against the type they meet: `Type.decls`
  (`findInitDecl`; a function is called, another value is a constant),
  for an explicit union its fields (`.num(5)`, `.none()`; a
  `Value.@"union"`), for an opaque type also the decls of the types it
  converts from (the result is converted). Until then
  `.name(args)` is a pending `Value.init_call`. They are resolved at
  function arguments with declared parameter types (also inside lists,
  maps, structs: `schema.resolveInits`), in the schema check, and in
  `sdn.eval(T)` (via Zig's `T.name`). Explicitly: `T.name(args)`, since
  inits are members of the type value (`host.Path.file("x")`).

### Types with behavior: opaque types
- Only Zig libraries define them (`Type.@"opaque"(name, doc, decls,
  .{ methods, value_type, coercions })`); SDN code uses objects.
  Values are `Value.@"opaque"` = `Opaque{ type, userdata }`; make them
  with `Opaque.of(&t, userdata)` (`typePtr()`, `info()`). The type pointer
  (not one to its `Info`) lets a type declare constants of itself.
- Coercions (`Opaque.Coercion`, `Fn = fn (ctx, Value) Error!Value`):
  `.from(&T, f)` converts values of `T` into the opaque type wherever it is
  expected (function arguments, schema fields, implicit union members:
  `schema.coercionFor`/`schema.coerce`, also in the check); the input
  first meets `T`, so `.from(&data_source, f)` accepts `.file("x")`.
  `.to(&T, f)` converts the opaque value where `T` is expected.
  `.to(value_type, f)` is the value view, `.to(&.string, f)` is `"$p"`.
  Plain types match by kind (`Type.sameAs`), others by pointer.
  `schema.compatible` knows both directions. Library files:
  `lib.opaque{ from: [types.string], to: [...] }` (declared coercions give
  unknown values of the target type; libgen writes them, without the
  `to` of `value`).
- Methods (only opaque types): `p.join("x")` calls the method with the
  receiver first. Any other `p.x` reads `x` from the value view;
  `value_type` declares its type so editors and checks don't need to call
  it (`unknown` values use it: `u.name` is an unknown string).
- `"$p"` uses the `.to(&.string)` coercion, else the value view. `==`,
  `switch` and sorting compare value views. JSON/ZON and `sdn.eval` into
  non-`Value` Zig types get the value view; without one, the value can't
  be converted.
- `DataSource` is the first opaque type: init `file(path)`, value view the
  path (`schema.sourcePath`).
- Library files declare opaque types (declaration only; Zig implements):
  `Path: lib.opaque{ decls{ file: lib.function{ params: [types.string] } },
  methods{ join: lib.function{ params: [types.string], returns: lib.self } },
  value: types.struct{ ... } }`. Inits return the type, methods get the
  value first (implicitly), `lib.self` is the type inside its declaration.
  `is` is an error there. The field name becomes the type's name.
  A constant decl (a Zig `Member` whose value isn't a function, e.g.
  `.default`) is written `default: lib.opaque_constant` and loads as a value of the
  type only known later.
- Zig types map to opaque SDN types with `pub const sdn_type = &t` and
  `pub fn fromOpaque(*const sdn.Opaque) T` or `!T` (an error fails the
  conversion: `cannot read Path: EmptyName`) (`sdn.eval`); `.file(...)`
  resolves against `sdn_type`'s decls.
- `ctx.expectUnion(T, value)`: converts an argument into a tagged union like
  `sdn.eval` (by value with `sdn_explicit = false`); fails the call with the
  conversion's message.
- Creating opaque values in library functions: `ctx.makeOpaque(T, value)`
  (copies into `ctx.arena`) or `ctx.makeOpaqueFromPtr(T, ptr)`; both use
  `T.sdn_type` and return `*Opaque` (`.{ .@"opaque" = o }`).
- Init calls remember where they are written (`InitCall.at`, a
  `Value.SourceToken` with its tree). When an init fails, the innermost one
  sets `CallContext.at`/`schema.Issue.at`, and errors point at its name
  (`.file()` inside `.run(...)`), not at the field. Tokens from another tree
  (schema defaults, libraries) are ignored (`SourceToken.in`). Resolving an
  init call also resolves its arguments against the init's `params`/`rest`.
- Fields with a type known from the schema (or `sdn.eval`'s `T`) resolve
  `.file(...)` right away while evaluating (`Eval.Options.expected`,
  `analysis.Options.expected`), so `"$out.dir"` works. Inits the type
  doesn't have stay pending there (Zig decl literals resolve later).
- Declaration sites: `Type.Member.source` and `Type.Field.source`
  (`Type.Source{ path, line, column, end_column }`), set when schema files
  (`schema.annotateFields`, following `types.struct{}`, `optional(...)`,
  `orelse`, `use` aliases) and library files (`lib.opaque` decls, methods,
  value fields) are loaded. Go to definition uses them for `.file`,
  `x.method`, `x.field` (value view), `T.file` and document fields declared
  by the schema; types without a file jump into the generated library
  (`libgen` positions `Path.decls.file`, `Path.methods.join`,
  `Path.value.dir`).
- Hover on `x.dir`, `x.join`, `T.file` shows the field/method/init with
  its type and doc (`ide.typePartAt`, shared with go to definition).
- A runner's description files opened in the editor get the runner's
  libraries (`Server.runnerDescribing`), so `use fs` in its schema works.
- While a document doesn't parse, `x.` after `x: .file(...)` completes from
  the expected type's init result type (`ide.initPlace`).
- The schema check checks values only known at run time by their type
  (`expected an integer, found a string (known when the program runs)`).
- Functions with declared `params` get their argument count checked by
  the evaluator (so native functions can index `args` safely).

### Lambdas and methods
- `[x] => expr`, `[x, y] => expr`, `[] => expr`; `args => expr` gets all
  arguments as one list. The body is exactly one expression; no type
  annotations (types come from where the lambda is used).
- Parameters shadow everything; the body also sees parameters of enclosing
  lambdas (`[x] => [y] => x + y`) and all names of the document. Recursion
  through a binding works up to 256 levels, then a clear error.
- In switch cases (`x => ...` before the arrow) there are no lambdas; in the
  prong value there are.
- Lambdas are function values: usable as `is:` of `lib.function`, as
  `use` bindings/fields (converters leave them out), and as method arguments.
  `types.function{ params: [...], returns: T }` describes them in schemas
  (the parameter count is checked).
- Methods (`src/methods.zig`; a field of the same name wins):
  lists `map filter find any all sort sortBy reverse len first last join`,
  strings `len upper lower split`, objects `keys values fields`
  (`fields()` gives `[{ name, value }]`). `sort`/`sortBy` are stable and
  sort numbers, strings, bools or compatible quantities.
- Evaluator: a closure keeps its evaluator (allocated in the arena, so a
  library file's lambda can run when another document calls it) and the
  frame of arguments around it. Errors in a body are reported once, at the
  body; called from another document, the message is passed on.
- Types: the evaluator records each lambda's first call (`Result.lambda_calls`:
  args and result). `lib.function` calls an `is` lambda once with unknown
  values of its `params` types (a probe) and checks the result against
  `returns`. Operators on unknown values are tried on a stand-in value of
  their type (`schema.sample`: int 1, float 1.0, string "", bool false), so
  `[n] => n + "x"` with `types.int` is an error and `n * 2` is an integer.
- LSP: hover on a parameter shows what it held (`obj: an object { name: a
  string }`), hover on `=>` the parameters and what it gives; `obj.`
  completes from that (also struct types of unknown values).
- LSP: params are `parameter` semantic tokens, hover/definition work;
  `xs.map([p] => p.` completes the fields of the items of `xs` (also after
  `filter`/`sort`/`sortBy`/`reverse`), even while the lambda doesn't parse
  yet (completion re-parses with a placeholder).

### Planned: type schemas
- Some form of type/schema expression so that the evaluator and the language
  server know what type a field expects (completion, validation, decl literals).
  Syntax not decided yet; the AST should leave room for a type on fields.

## Architecture

```
src/
  Tokenizer.zig   source -> tokens (tag + byte range); no allocation
  Ast.zig         flat AST (MultiArrayList nodes + extra_data), like std.zig.Ast
  Parse.zig       error-tolerant recursive descent
  render.zig      formatter (Ast + tokens + source -> canonical text), `sdn fmt`
  Sema.zig        name resolution: scopes, `use`, paths, units -> targets + errors
  Value.zig       runtime values, units, native function interface
  Module.zig      editable modules of functions/constants/units/nested modules
  stdlib.zig      default `std` (math, units, schema, library); `createStdLibrary(gpa)`
  Eval.zig        lazy evaluation into a `Value` tree, cycle detection
  convert.zig     Value -> JSON/ZON/SDN text, JSON/ZON -> Value
  overrides.zig   named library set, `--set`/`--cmd` style members
  typed.zig       `sdn.eval(T, gpa, source, options)`: evaluate into a Zig type
  schema.zig      `types` library, schema files, checking values (defaults, unit conversion)
  libfile.zig     `lib` library, library files written in SDN, `--lib name=file`
  methods.zig     methods of lists, strings and objects (`xs.map(f)`)
  libgen.zig      writes loaded libraries as library files (`sdn lib <name>`)
                  and schemas as schema files (`generateSchema`)
  runner.zig      runner descriptions (`--sdn-describe`), loading them, globs
  passes.zig      reading a document in passes (`sdn.passes`)
  test_types.zig  a host library with an opaque `Path`, for tests
examples/runner.zig  an example runner (`zig build example-runner`)
  analysis.zig    the steps every tool runs, incl. `std.schema`/`std.library`
  root.zig        public library module "sdn"
  main.zig        CLI: `sdn tokens|ast|check|fmt|convert <file>`
  ide.zig         editor features on byte offsets (no LSP dependency, tested)
  lsp/Server.zig  language server on lsp_kit, module `sdn_lsp` (only with -Dlsp)
```

- Comments are not tokens (except doc comments). The formatter re-scans the
  source between tokens to find them, like zig fmt.
- Newlines are not tokens. The parser checks the source between two tokens for
  `\n` when it needs to (for example, two fields on one line without a comma).
- Strings are tokenized into parts: `string_start`, `string_text`,
  `string_ref` (`$`) followed by `identifier`/`period` tokens for the path,
  `string_end`. Each multiline line is lexed the same way after its
  `multiline_string_start` (`\\`) and a zero-length `multiline_string_end` at
  the end of the line. A raw line (`#\\...`) is one `raw_string_line` token.

## Engine (library use)
- Main use: Zig programs read SDN as a config language. The CLI is for
  `fmt`, `check` and the LSP.
- Hosts register their own libraries and can edit `std` before evaluation:
  `var lib = try sdn.createStdLibrary(gpa)`, then
  `lib.put/addFunction/addModule/remove`.
- The language and `std` are OS-independent: no `std.os`. Hosts add OS
  functionality (environment, platform, ...) as their own libraries.
- Native functions read their arguments with `Context.expect*`:
  `expectArgs(struct { Value, Value }, args)`, `expectSingleArg(T, args)`,
  `expectStruct(T, fields)` (Zig defaults for missing fields; unknown
  fields are errors naming the expected ones). `??T` tells a missing field
  (outer null) from an explicit `null` (inner null).
- Types: `Type.any`, `.string`, ... are constants, `Type.int(.{})`,
  `.list(&t)`, `.optional(&t)`, `.@"struct"(name, fields)` build types.
  `&.int(.{})` is only valid in a global (comptime) const; inside a function
  it would point to a stack temporary.
- Entry point: `const parsed = try sdn.eval(Config, gpa, source, .{ .libraries = ..., .add_std = true, .diagnostics = &diag })`,
  `defer parsed.deinit()`. Converts into structs (defaults, optionals as
  null), tuples, tagged unions (`.tag(payload)`, `{ tag: payload }` or `.tag`; with
  `pub const sdn_explicit = false` chosen by the value's type, checked at
  comptime), enums,
  slices/arrays, strings, `sdn.Value`, `sdn.Value.Quantity`, `sdn.typed.Map(V)`
  (objects with any keys, `entries` in document order, `get`, `.empty`). Errors carry
  `line:column` and the field path (`a.b: 300 does not fit into u8`).
- Decl literals like Zig: `.name` is `T.name` (a constant of type `T`),
  `.name(args)` / `.name{ ... }` call `T.name`, which returns `T` or `!T`.
  An `std.mem.Allocator` parameter gets the result's arena. Without a target
  type, `.name(args)` evaluates to an `init_call` value.
- Integers (`i64`) and floats (`f64`) are separate. Quantities keep their unit;
  conversion comes later via schemas that define the target type.
- Importing other files will be done by host functions, so the host decides
  whether it is allowed.
- Integer `/` truncates, `%` is the remainder; mixed int/float gives a float.
- Terms: a module (`Module`) holds members and nested modules; a library is
  a top-level module under a name (`Module.Named`, `use std`). Hosts build
  them with `put/addFunction/addModule/getModule/submodule/remove`.
- A module can have its own value (`Module.value`), e.g. a
  host's `os` = "linux" with the member `os.theme`. Where the library is
  used as a value (operators, strings, calls, output) its own value is used.
  `os.x` looks up members first, then the fields of the own value.
  `--set os=...` sets the own value; `--set os.theme.x=...` turns
  the value `theme` into a module that keeps its value.
- Libraries are only reachable through `use` (`use tools`, then `tools.git`),
  except in a `use a.b` expression.

## Schemas
- A schema file is an SDN document whose fields are types from the `types`
  library; its root describes the document root:
  ```
  use types
  use std
  /// Shown in the title bar.
  name: types.string
  port: types.int{ min: 1, max: 65535 } orelse 8080
  font: types.quantity{ unit: std.units.pt }
  mode: types.enum(.fast, .safe) orelse .safe
  tags: types.list(types.string) orelse []
  ```
- Types: `any bool string int float number void`, `list(T)`, `optional(T)`,
  `map(T)` (any field names), `enum(.a, .b)`, `struct{ ... }`,
  `union{ a: T, b: types.void }`, `quantity{ unit: ..., dimension: "..." }`,
  `function{ params, returns }`, and the opaque type `DataSource`
  (`.file("path")`).
- `union{ explicit: false, text: types.string, src: pckr.Source }`
  (`Type.explicit = false`, `Type.implicitUnion`): the value is one of the
  field types, the field is chosen by the value (`schema.memberFor`), and the
  fields' inits are the union's (`findInitDecl` searches them: `.file("x")`).
  An opaque field also takes values it converts from (after a field of the
  value's own kind).
- Explicit unions: `.num(5)`, `.none` / `.none()` or `{ num: 5 }`. The
  check turns objects into `Value.@"union"{ name, val }` (`val` is `.null`
  for a field without payload); `u.num` reads the payload in documents,
  `Pass.value("u.num")` too. Output: `{ "num": 5 }` (JSON/ZON), `.num(5)`
  (libgen, previews). Zig defaults of union fields become `.num(5)`.
  Fields must take different kinds of values (int/float/number count as one,
  struct/map/explicit union as objects, opaque types by identity), share no
  init or enum literal name, and can't be any/optional/void/nothing
  (`schema.implicitConflict`). `explicit` is the option only with a bool value.
- `types.type`: the value must be a type (parameters of `list`, `map`,
  `optional`, `lib.function`'s `params`/`returns`).
- `types.nothing`: a function returning nothing (`std.schema`, `std.library`, or a library
  function with `returns: types.nothing`) may only be called directly in a
  `use` directive: `use std.schema(...)`; anywhere else it is an error. Calling a type with an object
  refines it: `doc`, `min`/`max` (int; a missing option keeps the limit,
  `null` removes it).
- Defaults belong to fields, not types: `T orelse value` (a `field_type`
  value: `Type.Field` with `default`) in a schema's root or a
  `types.struct{ ... }`. The default is checked against `T`; union fields
  can't have defaults. `orelse` on non-type values keeps its meaning.
- `///` comments become field docs (`Value.Field.doc`, `Type.Field.doc`).
- Checking fills in defaults (optional fields default to null), keeps the
  schema's field order, converts quantities into the schema's unit, and
  reports problems with a path (`window.width: ...`).
- `use a.b...` without a name is a directive: it is evaluated but binds
  nothing; its path may name a library directly.

## Configuration (`use std.schema(...)`, `use std.library{ ... }`)
```
use std.schema(.file("app.schema.sdn"))
use std.library{ tools: .file("tools.sdn") }
```
- Both return nothing, so they only work as root `use` directives.
  `std.schema` may appear once (a second one is an error); several
  `std.library` directives add up, a name configured twice is an error.
  `std.library({ ... })` and `std.library{ ... }` are the same call.
- Not `std.lib`: generated library files (`sdn lib std`) need `use lib`,
  and a root field `lib` would collide with it.
- Paths are relative to the document. `analysis.zig` runs the steps for
  every tool: evaluate only these directives (with the program's libraries),
  load the files, then resolve/evaluate the document with all libraries and
  check it against the schema.
- Programs override: a program schema (`--schema`, the Zig type in
  `sdn.eval`) makes the document's schema have no effect; program libraries
  win over configured ones with the same name; `ignore_document_libraries`
  turns them off. Without file access (`files`), naming files is an error.
- Which libraries each file sees: documents get the program's libraries
  (usually `std`) and the configured ones; schema files `std` + `types`;
  library files `std` + `types` + `lib` + the libraries loaded before.
- `sdn check` and the LSP recognize schema/library files by their root
  `use types` / `use lib` (`builtins_by_use`); these builtins rank below
  program and configured libraries.
- Units have an optional `factor` (base units per unit; length: meters).
  Same dimension + both factors: convertible, also in `1cm + 2pt` and
  comparisons (the right side is converted into the left side's unit).
- Not yet: list documents as schema roots; `sdn.eval(T)` doesn't convert
  units; LSP hover/completion don't use the schema yet.

## Library files (`use lib`)
```
//! Tools for the build.          (becomes the library doc)
use lib
use types
/// Greets someone.               (the doc, unless `doc:` is given)
greet: lib.function{ params: [types.string], returns: types.string, is: [name] => "Hello, $name" }
/// Only implemented by the program.
secret: lib.function{ params: [types.string], returns: types.string }
pi: 3.14159
units{ pica: lib.unit{ dimension: "length", factor: 0.0254 / 6 } }
os: lib.module{ value: "linux", members{ theme: "dark" } }
```
- Objects become nested modules, other values constants; `lib.unit` takes the
  field name as its name.
- `rest: T` (`Function.rest`): any number of further arguments after
  `params` (variadic), each checked and init-resolved against `T`; editors
  show `f(string, T...)`. With `is`, use a variadic lambda `args => ...`.
- `is` (optional, default null): a lambda (`is: [name] => "Hi, $name"`) or
  another function value. Arguments are checked against `params`, results
  against `returns`. There is no `.shell`: running commands or other OS
  access is up to the programs that use SDN (their own libraries).
- `createLibLibrary(gpa)` builds `lib` (stateless, no `io`).
- Without `is`, a call gives an `unknown` value of the `returns` type.
  Unknown values flow through operators, strings and calls; `check` and the
  LSP accept them, `convert` and `sdn.eval` report them as errors. `--cmd`
  can supply an implementation for the CLI.
- `--lib name=file` loads library files for the CLI (before `--set`/`--cmd`,
  which can override members).

## Formatter (`sdn fmt [--check] [--stdout] <file>`)
- 2-space indent; root items one per line without commas.
- Objects, lists and calls are one item per line (each with a comma) if the
  last item has a trailing comma or they contain comments, doc comments or
  multi-line parts; otherwise they collapse to one line (`{ a: 1, b: 2 }`).
- `name: { ... }` becomes `name{ ... }`; switch prongs are always one per line.
- `\\`/`#\\` values start on the line after `name:`; the comma follows on
  its own line.
- Comments between items and at line ends are kept, as are single blank
  lines. Comments inside expressions are refused for now (error with line).
- Every result is re-parsed and compared (same tree, same comments).

## Language server (`zig build -Dlsp=true`, then `sdn lsp [library options]`)
- `lsp_kit` is a lazy dependency, only fetched with `-Dlsp=true`. Programs
  that depend on sdn get the `sdn_lsp` module with `.lsp = true` and can run
  `sdn_lsp.runStdio(gpa, io, .{ .libraries = ... })` with their libraries.
- Features: diagnostics (syntax, names, evaluation, warning for a useless
  `#` at a string end), formatting, semantic tokens (incl. the `#` ref end),
  hover (value + doc comments / library docs), go to definition, completion
  of paths (`meta.`, `std.math.`, `"$meta.`), works on half-typed lines.
- With a schema (`--schema` or `std.schema`): schema problems as
  diagnostics, hover shows "Schema: <type>", the default and the schema doc;
  completion offers the missing fields of the object at the cursor (with
  type and doc, inserting `name: ` or `name{`) and, after `name: ` /
  `name: .`, enum values, union fields (`.none`, `.num($0)`), `true`/`false` and
  `null`. While the document has syntax errors, only the root `use`
  directives are evaluated (`Eval.evaluateDirectives`) so the schema stays.
- Go to definition: document names locally; members of library files in
  the file (`Module.source_path`, `Member.location`); members of libraries
  without a file in a generated buffer `sdn-lib:///<name>.sdn`, whose text
  the client gets with `workspace/executeCommand` `sdn.librarySource`
  (Neovim: a `BufReadCmd` autocmd for `sdn-lib://*`).
- Typing a name without a dot in a value (`val: m`) also offers longer
  paths whose last name starts with it: fields of the document's objects
  (`value.max`) and members of all libraries (`std.math.max`), filtered by
  the last name. For a library not imported yet, `use <lib>` is added: after
  the last `use x` import, else before the first `use` directive, else after
  the `//!` comments. Root `use` aliases count too: `use math: std.math`
  offers `math.max`.
- Hover on enum literals and inits (`.safe`, `.file(...)`) shows the init
  and doc from the expected type; arguments of init calls get the init's
  parameter types. Expected types offer their inits as completions (an
  opaque type also those of the types it converts from); opaque
  values (also unknown ones, and results of declared functions) complete
  methods plus the fields of `value_type`.
- Functions and struct fields are inserted as snippets with the closing
  bracket and the cursor inside: `std.math.max($0)`, `lib.function{$0}`.
- Expected types also come from function parameters: inside
  `lib.function{ ... }`, `std.library{ ... }` etc. completion and hover use
  the builtin functions' signatures (`Function.params`). Completing a
  function inserts `name{` if it takes one object, else `name(`.
- Full document sync; each change re-parses, resolves and evaluates (so
  `--cmd` functions run on every change).
- Dependencies: documents remember the files their `std.schema`/`std.library` name
  (`Analysis.dependencies`). The server reads those files from open
  documents first (unsaved edits count), and re-analyzes dependents when a
  file is edited, opened, closed, or changes on disk. For disk changes it
  registers `workspace/didChangeWatchedFiles` for `**/*.sdn` if the client
  supports dynamic registration (Neovim on Linux: enable it per server with
  `capabilities.workspace.didChangeWatchedFiles.dynamicRegistration = true`).

## Conversion
- `sdn convert` evaluates SDN and writes JSON or ZON; JSON/ZON are converted
  to SDN (or to each other) without evaluation.
- Quantities: `{ "value": 69, "unit": "pt" }` / `.{ .value = 69, .unit = "pt" }`.
  Enum literals become strings in JSON. Functions, libraries and units can't
  be converted. ZON `.{}` becomes an empty object.
- Names that aren't plain SDN names are written as `@"..."`.
- Fields and list elements that can't be converted are left out with an
  info message (functions, units, libraries without their own value,
  infinity/NaN in JSON/SDN, quantities in SDN, names with quotes in SDN).
- Library members from the command line: `--set path=<sdn value>`,
  `--cmd path=<shell command>` (a function; arguments are passed to the
  command, lists/objects as JSON; stdout is the result), `--no-std`.

## Runners (programs reading SDN) and the LSP
- A runner is an executable; with `--sdn-describe <dir>` it writes its
  schema and libraries as SDN files: `description.sdn` (index, read with
  `sdn.eval(runner.Index)`), `schema.sdn`, `libraries/<name>.sdn`. Zig
  runners: `if (try sdn.runner.handleArgs(gpa, io, args[1..], .{ .schema =
  sdn.schemaOf(Config), .libraries = libs })) return;`.
- `sdn.schemaOf(T)`: schema from a Zig type (int ranges, optionals,
  slices, enums, unions, `typed.Map(V)` as `map(V)`, Zig defaults as field defaults, `sdn_type`,
  `pub const sdn_docs = .{ .field = "doc" }`; deep/recursive types end in
  `any`).
- Library files of a description may use the types of earlier libraries
  (`libgen.generateWith` writes `use other` and `other.Path`); schema files
  see the program's and configured libraries (`use pkg`, `pkg.Path`). The
  analysis loads `std.library` before `std.schema` for that.
- The LSP learns runners from the editor: `initializationOptions =
  { runners = { { command = {...}, documents = { "**/package.sdn" } } } }`
  or `sdn lsp --runner "<cmd>"` (all documents). It appends
  `--sdn-describe <cache>/runners/<hash>` (cache: `$XDG_CACHE_HOME/sdn`,
  `~/.cache/sdn`), loads the description (`runner.load`) and uses it like
  program settings for documents matching the globs (`runner.matchesPath`:
  relative patterns match at any directory). It watches a runner given as
  a path and describes it again when it changes; errors go to
  `window/showMessage`. A new description loads into a fresh arena; the
  old one is freed after the documents were checked again.
- Passes (`sdn.passes`, src/passes.zig) for runners that work between
  evaluations (fetch, build): `Document.init(gpa, source, .{ .schema })`
  once, then `doc.evaluate(libraries)` per pass with that pass's library
  implementations. `Pass.ok/report/value(path)/isKnown(path)/get(T, path,
  diag)`; `get` fails with `error.NotKnownYet` ("'build' is only known in
  a later pass", with location) if a part isn't known yet.
- Passes are incremental: the tree is parsed once (session arena in the
  `Document`); `analysis.resolve` (config + sema) runs again only when the
  libraries change (names or `*Module` pointers, or `doc.reset()`), and
  then all values are dropped. Otherwise `Eval.State.evaluate` keeps
  `field`/`use` slots that are done and not tainted; failed slots and
  tainted ones are evaluated again. Tainted = the slot's value isn't
  completely known (`Context.isKnown`: `.unknown`, pending opaques) or its
  evaluation saw such a value: a function result (`Context.unknown_seen`,
  set in `Context.callFunction` and Eval's direct call) or a tainted slot
  it read. So a known opaque made from a pending argument is evaluated
  again. Libraries must outlive the document and stay the same objects;
  runners change their userdata state between passes. Values of all
  passes live in the session arena (it grows with what is re-evaluated);
  the schema check (`analysis.checkResult`) runs per pass in the pass
  arena. A `Pass` stays valid until the document is freed, but its
  `result.slots` are the shared state.
- Pending values: an opaque value whose value view is `.unknown` (e.g. a
  dependency described but not fetched; the spec is in its userdata).
  `p.exe` is then an unknown of the view's field type, `"$p.exe"` an
  unknown string, `==`/`<` unknown bools. In the editor the same functions
  (declared without implementation) give plain unknown values: same typing.
- Type errors show up in the first pass, before anything is fetched.
- Hosts can still embed the LSP (`sdn_lsp.runStdio`) with their libraries.

## Conventions
- `zig build test` must pass. Formatter tests also check idempotency.
- Golden-file tests live in `tests/`.
