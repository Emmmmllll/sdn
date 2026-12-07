//! The default `std` library. Hosts can edit it before evaluation or leave
//! it out entirely.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Module = @import("Module.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Unit = value_types.Unit;
const Type = value_types.Type;
const schema = @import("schema.zig");
const Context = value_types.Context;
const Error = value_types.Error;

pub fn createStdLibrary(gpa: Allocator) Allocator.Error!Module {
    var lib: Module = .{ .doc = "The SDN standard library." };
    errdefer lib.deinit(gpa);

    const math = try lib.addModule(gpa, "math", "Math functions and constants.");
    try math.put(gpa, "pi", .{ .float = std.math.pi }, "The ratio of a circle's circumference to its diameter.");
    try math.put(gpa, "e", .{ .float = std.math.e }, "Euler's number.");
    try math.put(gpa, "pow", .{ .function = &pow_fn }, "`pow(base, exponent)`");
    try math.put(gpa, "sqrt", .{ .function = &sqrt_fn }, "`sqrt(x)`");
    try math.put(gpa, "abs", .{ .function = &abs_fn }, "`abs(x)`");
    try math.put(gpa, "min", .{ .function = &min_fn }, "`min(a, b, ...)`");
    try math.put(gpa, "max", .{ .function = &max_fn }, "`max(a, b, ...)`");

    const units = try lib.addModule(gpa, "units", "Units for quantities like `12pt`. Bind them with `use pt: std.units.pt`.");
    for (&length_units) |*unit| {
        try units.put(gpa, unit.name, .{ .unit = unit }, "A unit of length.");
    }

    try lib.put(gpa, "schema", .{ .function = &schema_fn }, schema_fn.doc);
    try lib.put(gpa, "library", .{ .function = &library_fn }, library_fn.doc);

    return lib;
}

const length_units = [_]Unit{
    .{ .name = "mm", .dimension = "length", .factor = 0.001 },
    .{ .name = "cm", .dimension = "length", .factor = 0.01 },
    .{ .name = "m", .dimension = "length", .factor = 1 },
    .{ .name = "in", .dimension = "length", .factor = 0.0254 },
    .{ .name = "pt", .dimension = "length", .factor = 0.0254 / 72.0 },
    // CSS pixels: 96 per inch.
    .{ .name = "px", .dimension = "length", .factor = 0.0254 / 96.0 },
};

/// `std.schema` and `std.library`, which tools look for to find what a
/// document configures (see `analysis.zig`).
pub const schema_function = &schema_fn;
pub const library_function = &library_fn;
const schema_fn: value_types.Function = .{
    .call = checkSchema,
    .params = &.{&schema.data_source},
    .returns = &.nothing,
    .doc =
    \\`use std.schema(.file("schema.sdn"))`: the schema this document is checked
    \\against, relative to the document. A program can set its own schema; this
    \\one then has no effect.
    ,
};
const source_map: Type = .map(&schema.data_source);
const library_fn: value_types.Function = .{
    .call = checkLibrary,
    .params = &.{&source_map},
    .returns = &.nothing,
    .doc =
    \\`use std.library{ name: .file("lib.sdn"), ... }`: library files this document can
    \\`use`, relative to the document. A library of the program with the same
    \\name wins.
    ,
};
const optional_string: Type = .{ .kind = .{ .optional = &.string } };
const pow_fn: value_types.Function = .{ .call = pow, .params = &.{ &.number, &.number }, .returns = &.number };
const sqrt_fn: value_types.Function = .{ .call = sqrt, .params = &.{&.number}, .returns = &.number };
const abs_fn: value_types.Function = .{ .call = abs, .params = &.{&.number}, .returns = &.number };
const min_fn: value_types.Function = .{ .call = min };
const max_fn: value_types.Function = .{ .call = max };

/// Checks `std.schema(...)` and returns its argument. Tools read it and
/// load the file (see `analysis.zig`).
fn checkSchema(ctx: *Context, args: []const Value) Error!Value {
    const source = try ctx.expectSingleArgValue(args);
    _ = try fileOf(ctx, source, "the schema");
    return source;
}

/// Checks `std.library{ ... }` and returns its argument.
fn checkLibrary(ctx: *Context, args: []const Value) Error!Value {
    const libraries = try ctx.expectSingleArg([]const Value.Field, args);
    for (libraries) |library| _ = try fileOf(ctx, library.value, library.name);
    return args[0];
}

/// The path in `.file("path")`.
pub fn fileOf(ctx: *Context, value: Value, what: []const u8) Error![]const u8 {
    if (value == .decl_call and std.mem.eql(u8, value.decl_call.name, "file") and
        value.decl_call.args.len == 1 and value.decl_call.args[0] == .string)
    {
        return value.decl_call.args[0].string;
    }
    return ctx.fail("'{s}' must be .file(\"path\"), found {s}", .{ what, value.kindName() });
}

fn pow(ctx: *Context, args: []const Value) Error!Value {
    const base, const exp = try ctx.expectArgs(struct { Value, Value }, args);
    // Stay an integer when both are integers and the exponent isn't negative.
    if (base == .int and exp == .int and exp.int >= 0) {
        const result = std.math.powi(i64, base.int, exp.int) catch
            return ctx.fail("pow({d}, {d}) overflows", .{ base.int, exp.int });
        return .{ .int = result };
    }
    return .{ .float = std.math.pow(
        f64,
        try ctx.expectFloat(base),
        try ctx.expectFloat(exp),
    ) };
}

fn sqrt(ctx: *Context, args: []const Value) Error!Value {
    const f = try ctx.expectSingleArg(f64, args);
    return .{ .float = @sqrt(f) };
}

fn abs(ctx: *Context, args: []const Value) Error!Value {
    const arg = try ctx.expectSingleArgValue(args);
    return switch (arg) {
        .int => |i| blk: {
            if (i == std.math.minInt(i64)) return ctx.fail("abs({d}) overflows", .{i});
            break :blk .{ .int = @intCast(@abs(i)) };
        },
        else => .{ .float = @abs(try ctx.expectFloat(args[0])) },
    };
}

fn min(ctx: *Context, args: []const Value) Error!Value {
    return extreme(ctx, args, .lt);
}

fn max(ctx: *Context, args: []const Value) Error!Value {
    return extreme(ctx, args, .gt);
}

/// `min`/`max` of numbers, or of quantities with the same unit.
fn extreme(ctx: *Context, args: []const Value, op: std.math.CompareOperator) Error!Value {
    if (args.len == 0) return ctx.fail("expected at least 1 argument", .{});
    var best = args[0];
    for (args) |arg| {
        if (std.math.compare(try comparable(ctx, arg, args[0]), op, try comparable(ctx, best, args[0]))) best = arg;
    }
    return best;
}

/// The number to compare `value` by. Quantities must share `first`'s unit.
fn comparable(ctx: *Context, value: Value, first: Value) Error!f64 {
    if (value != .quantity and first != .quantity) return ctx.expectFloat(value);
    if (value != .quantity or first != .quantity or value.quantity.unit != first.quantity.unit) {
        return ctx.fail("cannot compare {s} and {s}", .{ value.kindName(), first.kindName() });
    }
    return switch (value.quantity.number) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
    };
}

test "std library functions" {
    const gpa = std.testing.allocator;
    var lib = try createStdLibrary(gpa);
    defer lib.deinit(gpa);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: Context = .{ .arena = arena.allocator() };

    const math = lib.get("math").?.value.module;
    const call = struct {
        fn call(c: *Context, l: *const Module, name: []const u8, args: []const Value) Error!Value {
            return l.get(name).?.value.function.call(c, args);
        }
    }.call;
    try std.testing.expectEqual(Value{ .int = 1024 }, try call(&ctx, math, "pow", &.{ .{ .int = 2 }, .{ .int = 10 } }));
    try std.testing.expectEqual(Value{ .float = 0.5 }, try call(&ctx, math, "pow", &.{ .{ .int = 2 }, .{ .int = -1 } }));
    try std.testing.expectEqual(Value{ .int = 3 }, try call(&ctx, math, "max", &.{ .{ .int = 1 }, .{ .int = 3 }, .{ .float = 2.5 } }));
    try std.testing.expectError(error.CallFailed, call(&ctx, math, "pow", &.{.{ .int = 2 }}));
    try std.testing.expectEqualStrings("expected 2 argument(s), found 1", ctx.message.?);

    try std.testing.expect(lib.get("units").?.value.module.get("pt").?.value == .unit);
}
