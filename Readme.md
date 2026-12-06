# sdn - Some data notation

sdn is a data notation which is meant for humans.
Even though it is NOT a programming language, it
has some nice features which allow function calling,
a type system, libraries, expression evaluation and more.

sdn tries to be more flexible and readable than `json`. However,
it also tries to be less flexible than `lua`. Since it's purpose
is not programming, but defining data and validating data.

## Schema
The sdn executable has schema checks built in.
Schemas are also written in sdn. In addition to the classic
sdn files, schemas have access to the 'types' library.

```sdn
//! ExampleSchema.sdn
//! - A list of people
use types
use string: types.string
use struct: types.struct
use int:    types.int

use Person: struct{
    name: string,
    age: int,
}

people: types.list(Person)
```

```
//! ExampleData.sdn
use std

people: [
    { name: "Name", age: 27 },
    { name: "Name2", age: 23 },
    //...
]
```

check with `sdn check ExampleData.sdn --schema ExampleSchema.sdn`

## Libraries
Libraries can either be added by the runtime or be written in sdn.
Additional to the access of schemas to `types`, libraries also have
access to the `lib` library.
```
//! ExampleLib.sdn
use lib
use types

constants{
    three: 3,
}

greet: lib.function(
    params: [types.string],
    returns: types.string,
    run: [name] => "Hi, $name",
),

/// this is a function definition without implementation
/// which must still be defined by the runtime
some_function: lib.function(params: [], returns: types.string),
```

```
//! Data.dn
use example

greeting: example.greet("Name"),
value: example.some_function(),
```

use with `sdn check Data.sdn --lib example=ExampleLib.sdn`

## Formatter
A formatter is built into the sdn executable.

run with `sdn fmt <file>`


## Converter
A converter to/from the following languages is built into the sdn executable:
- json
- zon

converting from sdn checks and executes all expressions.

run with `sdn convert <file>`

## IDE support (Language Server)
A lsp is built into the sdn executable (if compiled with `-Dlsp=true`):

The schema and libraries can also be defined in the sdn data file with
the `std.config` function call:

```
//! Data.sdn
use std
use std.config{
    schema: .file("path/to/schema.sdn"),
    libraries{
        example: .file("path/to/lib.sdn"),
    }
}

```
These can be overwritten by the runtime, however they are used by default and
an easy way to configure the lsp without changing the lsp arguments

### Neovim 0.12 or higher
in `ide/nvim` are parts that can be added to the neovim config for lsp support

## AI disclaimer
As of now many ai usage was involved around building the tools for sdn (formatter, tokenizer, parser, execution engine, lsp, ...)
Claude.md contains a detailed description which is used by the ai agent
