//! Runtime values of the SDN engine, and the types native functions use.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Library = @import("Library.zig");

pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    float: f64,
    string: []const u8,
    /// `.name`, without the dot.
    enum_literal: []const u8,
    /// A number with a unit, e.g. `69pt`.
    quantity: Quantity,
    list: []const Value,
    /// Fields in the order they were written.
    object: []const Field,
    function: *const Function,
    library: *const Library,
    unit: *const Unit,
    /// `.name(args)` or `.name{ ... }`: a call of a decl literal. It is
    /// resolved when the value is converted into a Zig type that has a
    /// function `name` (see `sdn.eval`).
    decl_call: *const DeclCall,
    /// A type from the `types` library, used by schemas.
    type: *const Type,
    /// A value of this type that is only known when the program runs, e.g.
    /// the result of a library function declared without `run`.
    unknown: *const Type,

    pub const DeclCall = struct {
        name: []const u8,
        args: []const Value,
    };

    pub const Field = struct {
        name: []const u8,
        value: Value,
        /// The field's `///` doc comments, joined with newlines.
        doc: []const u8 = "",
    };

    pub const Quantity = struct {
        number: Number,
        unit: *const Unit,
    };

    pub const Number = union(enum) {
        int: i64,
        float: f64,
    };

    /// A library with its own value stands for that value wherever a plain
    /// value is needed. Other values are returned unchanged.
    pub fn resolved(value: Value) Value {
        var v = value;
        while (v == .library) v = v.library.value orelse break;
        return v;
    }

    /// Name of the value's kind, for messages ("expected a number, found a string").
    pub fn kindName(value: Value) []const u8 {
        return switch (value) {
            .null => "null",
            .bool => "a bool",
            .int => "an integer",
            .float => "a float",
            .string => "a string",
            .enum_literal => "an enum literal",
            .quantity => "a quantity",
            .list => "a list",
            .object => "an object",
            .function => "a function",
            .library => "a library",
            .unit => "a unit",
            .decl_call => "a decl literal call",
            .type => "a type",
            .unknown => "a value only known at run time",
        };
    }
};

/// A unit such as `pt`.
pub const Unit = struct {
    name: []const u8,
    /// e.g. "length"
    dimension: []const u8,
    /// How many base units of the dimension one of this unit is (for
    /// length: meters). Units of the same dimension that both have a factor
    /// can be converted into each other.
    factor: ?f64 = null,

    /// Converts `number` in `from` into `to`, or null if that isn't possible.
    pub fn convert(number: f64, from: *const Unit, to: *const Unit) ?f64 {
        if (from == to) return number;
        if (!std.mem.eql(u8, from.dimension, to.dimension)) return null;
        const from_factor = from.factor orelse return null;
        const to_factor = to.factor orelse return null;
        return number * from_factor / to_factor;
    }
};

/// A schema type. See `schema.zig`.
pub const Type = struct {
    kind: Kind,
    /// Used when a struct field with this type is missing.
    default: ?Value = null,
    doc: []const u8 = "",
    /// The name of a named type like `Execution`, used in messages.
    name: []const u8 = "",

    pub const Kind = union(enum) {
        any,
        bool,
        string,
        int: struct { min: ?i64 = null, max: ?i64 = null },
        float,
        /// An integer or a float.
        number,
        /// One of the given enum literal names.
        @"enum": []const []const u8,
        list: *const Type,
        optional: *const Type,
        @"struct": []const Field,
        /// Exactly one of the fields; `void` fields take no payload.
        @"union": []const Field,
        quantity: struct { dimension: ?[]const u8 = null, unit: ?*const Unit = null },
        void,
        /// One of the decl literal calls in `options` (like `.file("x")`),
        /// or else a value of `other`.
        decl: struct { options: []const DeclOption, other: ?*const Type = null },
        /// An object with any field names whose values have this type.
        map: *const Type,
        /// A type, e.g. `types.string` (for `types.list(T)` and friends).
        type,
        /// No value: a function returning nothing can only be called in a
        /// `use` directive, like `use std.config{ ... }`.
        nothing,
        /// A function value, e.g. a lambda `[x] => x * 2`.
        function: struct { params: ?[]const *const Type = null, returns: ?*const Type = null },
    };

    pub const DeclOption = struct {
        name: []const u8,
        params: []const *const Type = &.{},
        /// Any number of arguments of the last parameter type.
        variadic: bool = false,
        doc: []const u8 = "",
    };

    pub const Field = struct {
        name: []const u8,
        type: *const Type,
        doc: []const u8 = "",
    };
};

/// A function implemented in Zig.
pub const Function = struct {
    call: *const fn (ctx: *Context, args: []const Value) Error!Value,
    /// Passed back to `call` as `ctx.userdata`, for functions that need state.
    userdata: ?*anyopaque = null,
    /// The parameter types, if declared (library files). Shown by the
    /// language server.
    params: ?[]const *const Type = null,
    /// The result type, if declared.
    returns: ?*const Type = null,
    doc: []const u8 = "",
    /// Gets called with values only known at run time (instead of the
    /// evaluator giving up on the call). Set for functions from library files.
    accepts_unknown: bool = false,
};

pub const Error = error{ OutOfMemory, CallFailed };

/// What a native function gets from the engine.
pub const Context = struct {
    /// Lives as long as the evaluation result. Allocate returned values here.
    arena: Allocator,
    userdata: ?*anyopaque = null,
    /// Set by `fail`.
    message: ?[]const u8 = null,
    /// The evaluator making the call (opaque); lambdas use it to tell
    /// whether their errors were already reported.
    evaluator: ?*anyopaque = null,
    /// The error was already reported (e.g. inside a lambda body); the
    /// caller shouldn't add another message.
    reported: bool = false,

    /// Records an error message and returns `error.CallFailed`.
    pub fn fail(ctx: *Context, comptime fmt: []const u8, args: anytype) Error {
        ctx.message = try std.fmt.allocPrint(ctx.arena, fmt, args);
        return error.CallFailed;
    }

    /// Calls a function value (a callback like the `f` in `list.map(f)`).
    pub fn callFunction(ctx: *Context, function: *const Function, args: []const Value) Error!Value {
        var inner = ctx.*;
        inner.userdata = function.userdata;
        inner.message = null;
        inner.reported = false;
        const result = function.call(&inner, args);
        ctx.message = inner.message;
        ctx.reported = inner.reported;
        return result;
    }

    /// Checks the argument count.
    pub fn expectArgs(ctx: *Context, args: []const Value, count: usize) Error!void {
        if (args.len != count) return ctx.fail("expected {d} argument(s), found {d}", .{ count, args.len });
    }

    pub fn float(ctx: *Context, value: Value) Error!f64 {
        return switch (value) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => ctx.fail("expected a number, found {s}", .{value.kindName()}),
        };
    }

    pub fn string(ctx: *Context, value: Value) Error![]const u8 {
        return switch (value) {
            .string => |s| s,
            else => ctx.fail("expected a string, found {s}", .{value.kindName()}),
        };
    }
};
