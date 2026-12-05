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

    pub const DeclCall = struct {
        name: []const u8,
        args: []const Value,
    };

    pub const Field = struct {
        name: []const u8,
        value: Value,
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
        };
    }
};

/// A unit such as `pt`. Units of the same dimension can later be converted
/// into each other; for now a quantity only remembers its unit.
pub const Unit = struct {
    name: []const u8,
    /// e.g. "length"
    dimension: []const u8,
};

/// A function implemented in Zig.
pub const Function = struct {
    call: *const fn (ctx: *Context, args: []const Value) Error!Value,
    /// Passed back to `call` as `ctx.userdata`, for functions that need state.
    userdata: ?*anyopaque = null,
};

pub const Error = error{ OutOfMemory, CallFailed };

/// What a native function gets from the engine.
pub const Context = struct {
    /// Lives as long as the evaluation result. Allocate returned values here.
    arena: Allocator,
    userdata: ?*anyopaque = null,
    /// Set by `fail`.
    message: ?[]const u8 = null,

    /// Records an error message and returns `error.CallFailed`.
    pub fn fail(ctx: *Context, comptime fmt: []const u8, args: anytype) Error {
        ctx.message = try std.fmt.allocPrint(ctx.arena, fmt, args);
        return error.CallFailed;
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
