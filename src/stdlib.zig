//! The default `std` library. Hosts can edit it before evaluation or leave
//! it out entirely.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Library = @import("Library.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Unit = value_types.Unit;
const Context = value_types.Context;
const Error = value_types.Error;

pub const Config = struct {
    /// Environment for `std.os.env`. Without it, `std.os.env` doesn't exist.
    environ: ?*const std.process.Environ.Map = null,
};

pub fn createStdLibrary(gpa: Allocator, config: Config) Allocator.Error!Library {
    var lib: Library = .{ .doc = "The SDN standard library." };
    errdefer lib.deinit(gpa);

    const math = try lib.addLibrary(gpa, "math", "Math functions and constants.");
    try math.put(gpa, "pi", .{ .float = std.math.pi }, "The ratio of a circle's circumference to its diameter.");
    try math.put(gpa, "e", .{ .float = std.math.e }, "Euler's number.");
    try math.put(gpa, "pow", .{ .function = &pow_fn }, "`pow(base, exponent)`");
    try math.put(gpa, "sqrt", .{ .function = &sqrt_fn }, "`sqrt(x)`");
    try math.put(gpa, "abs", .{ .function = &abs_fn }, "`abs(x)`");
    try math.put(gpa, "min", .{ .function = &min_fn }, "`min(a, b, ...)`");
    try math.put(gpa, "max", .{ .function = &max_fn }, "`max(a, b, ...)`");

    const units = try lib.addLibrary(gpa, "units", "Units for quantities like `12pt`. Bind them with `use pt: std.units.pt`.");
    for (&length_units) |*unit| {
        try units.put(gpa, unit.name, .{ .unit = unit }, "A unit of length.");
    }

    try lib.put(gpa, "schema", .{ .function = &schema_fn },
        \\`use std.schema{ file: "schema.sdn" }` checks this document against a schema file.
        \\Only allowed if the program reading the document doesn't set a schema itself.
    );

    const os = try lib.addLibrary(gpa, "os", "The operating system the program runs on.");
    try os.put(gpa, "current", .{ .enum_literal = @tagName(builtin.os.tag) }, "The current OS, e.g. `.linux` or `.windows`.");
    if (config.environ) |environ| {
        try os.addFunction(gpa, "env", .{
            .call = env,
            .userdata = @constCast(environ),
        }, "`env(name)`: the environment variable `name`, or null.");
    }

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

const schema_fn: value_types.Function = .{ .call = schemaFile };
const pow_fn: value_types.Function = .{ .call = pow };
const sqrt_fn: value_types.Function = .{ .call = sqrt };
const abs_fn: value_types.Function = .{ .call = abs };
const min_fn: value_types.Function = .{ .call = min };
const max_fn: value_types.Function = .{ .call = max };

fn schemaFile(ctx: *Context, args: []const Value) Error!Value {
    try ctx.expectArgs(args, 1);
    const file = for (switch (args[0]) {
        .object => |fields| fields,
        else => return ctx.fail("expected {{ file: \"...\" }}, found {s}", .{args[0].kindName()}),
    }) |f| {
        if (std.mem.eql(u8, f.name, "file")) break try ctx.string(f.value);
    } else return ctx.fail("missing field 'file'", .{});
    if (ctx.schema_set) return ctx.fail("the program reading this document already sets a schema", .{});
    const loader = ctx.schema_loader orelse return ctx.fail("std.schema needs a program that can load files", .{});
    return .{ .type = try loader.load(loader.context, ctx, file) };
}

fn pow(ctx: *Context, args: []const Value) Error!Value {
    try ctx.expectArgs(args, 2);
    // Stay an integer when both are integers and the exponent isn't negative.
    if (args[0] == .int and args[1] == .int and args[1].int >= 0) {
        const result = std.math.powi(i64, args[0].int, args[1].int) catch
            return ctx.fail("pow({d}, {d}) overflows", .{ args[0].int, args[1].int });
        return .{ .int = result };
    }
    return .{ .float = std.math.pow(f64, try ctx.float(args[0]), try ctx.float(args[1])) };
}

fn sqrt(ctx: *Context, args: []const Value) Error!Value {
    try ctx.expectArgs(args, 1);
    return .{ .float = @sqrt(try ctx.float(args[0])) };
}

fn abs(ctx: *Context, args: []const Value) Error!Value {
    try ctx.expectArgs(args, 1);
    return switch (args[0]) {
        .int => |i| blk: {
            if (i == std.math.minInt(i64)) return ctx.fail("abs({d}) overflows", .{i});
            break :blk .{ .int = @intCast(@abs(i)) };
        },
        else => .{ .float = @abs(try ctx.float(args[0])) },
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
    if (value != .quantity and first != .quantity) return ctx.float(value);
    if (value != .quantity or first != .quantity or value.quantity.unit != first.quantity.unit) {
        return ctx.fail("cannot compare {s} and {s}", .{ value.kindName(), first.kindName() });
    }
    return switch (value.quantity.number) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
    };
}

fn env(ctx: *Context, args: []const Value) Error!Value {
    try ctx.expectArgs(args, 1);
    const environ: *const std.process.Environ.Map = @ptrCast(@alignCast(ctx.userdata.?));
    const value = environ.get(try ctx.string(args[0])) orelse return .null;
    return .{ .string = value };
}

test "std library functions" {
    const gpa = std.testing.allocator;
    var lib = try createStdLibrary(gpa, .{});
    defer lib.deinit(gpa);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: Context = .{ .arena = arena.allocator() };

    const math = lib.get("math").?.value.library;
    const call = struct {
        fn call(c: *Context, l: *const Library, name: []const u8, args: []const Value) Error!Value {
            return l.get(name).?.value.function.call(c, args);
        }
    }.call;
    try std.testing.expectEqual(Value{ .int = 1024 }, try call(&ctx, math, "pow", &.{ .{ .int = 2 }, .{ .int = 10 } }));
    try std.testing.expectEqual(Value{ .float = 0.5 }, try call(&ctx, math, "pow", &.{ .{ .int = 2 }, .{ .int = -1 } }));
    try std.testing.expectEqual(Value{ .int = 3 }, try call(&ctx, math, "max", &.{ .{ .int = 1 }, .{ .int = 3 }, .{ .float = 2.5 } }));
    try std.testing.expectError(error.CallFailed, call(&ctx, math, "pow", &.{.{ .int = 2 }}));
    try std.testing.expectEqualStrings("expected 2 argument(s), found 1", ctx.message.?);

    // Without an environment there is no `env`.
    try std.testing.expect(lib.get("os").?.value.library.get("env") == null);
    try std.testing.expect(lib.get("units").?.value.library.get("pt").?.value == .unit);
}
