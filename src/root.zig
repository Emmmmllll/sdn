//! SDN library: tokenizer, parser, formatter and evaluator.

pub const Tokenizer = @import("Tokenizer.zig");
pub const Token = Tokenizer.Token;
pub const Ast = @import("Ast.zig");
pub const Sema = @import("Sema.zig");
pub const Eval = @import("Eval.zig");
pub const convert = @import("convert.zig");
pub const render = @import("render.zig");
/// Editor features for the language server.
pub const ide = @import("ide.zig");
pub const overrides = @import("overrides.zig");

/// Reading SDN into Zig types, see `typed.zig`.
pub const typed = @import("typed.zig");
pub const eval = typed.eval;
pub const fromValue = typed.fromValue;
pub const schemaOf = typed.schemaOf;
pub const Map = typed.Map;
pub const Opaque = @import("Value.zig").Opaque;
pub const Parsed = typed.Parsed;
pub const Diagnostics = typed.Diagnostics;
pub const EvalOptions = typed.Options;
pub const Module = @import("Module.zig");
pub const Value = @import("Value.zig").Value;
pub const Unit = @import("Value.zig").Unit;
pub const Function = @import("Value.zig").Function;
pub const CallContext = @import("Value.zig").Context;
/// What native functions return on failure.
pub const CallError = @import("Value.zig").Error;
pub const stdlib = @import("stdlib.zig");
pub const createStdLibrary = stdlib.createStdLibrary;
pub const schema = @import("schema.zig");
pub const Type = @import("Value.zig").Type;
pub const createTypesLibrary = schema.createTypesLibrary;
/// The steps every tool runs on a document, including `std.schema` and `std.library`.
pub const analysis = @import("analysis.zig");
/// Writes loaded libraries as library files.
pub const libgen = @import("libgen.zig");
/// Library files written in SDN (`use lib`).
pub const libfile = @import("libfile.zig");
/// Runners describe their schema and libraries for the language server.
pub const runner = @import("runner.zig");
/// Reading a document in passes (runners that fetch or build in between).
pub const passes = @import("passes.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
