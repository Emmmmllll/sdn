//! Schemas: the `types` library, schema files and checking values.
//!
//! A schema file is an SDN document whose fields are types:
//!
//!     use types
//!     use std
//!     /// The name shown in the title bar.
//!     name: types.string
//!     port: types.int{ min: 1, max: 65535, default: 8080 }
//!     size: types.quantity{ unit: std.units.pt }
//!     mode: types.enum(.fast, .safe)
//!     tags: types.list(types.string){ default: [] }
//!
//! Calling a type with an object refines it: `default`, `doc`, and `min` /
//! `max` for integers. `///` comments become the fields' docs.
//!
//! `check` checks a value against a type, fills in defaults and converts
//! quantities into the expected unit.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Sema = @import("Sema.zig");
const Eval = @import("Eval.zig");
const Library = @import("Library.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Type = value_types.Type;
const Unit = value_types.Unit;
const Context = value_types.Context;
const Error = value_types.Error;

// ---------------------------------------------------------------------------
// The `types` library

pub fn createTypesLibrary(gpa: Allocator) Allocator.Error!Library {
    var lib: Library = .{ .doc = "Types for schemas and library files." };
    errdefer lib.deinit(gpa);
    try lib.put(gpa, "any", .{ .type = &any }, "Any value.");
    try lib.put(gpa, "bool", .{ .type = &boolean }, "`true` or `false`.");
    try lib.put(gpa, "string", .{ .type = &string }, "A string.");
    try lib.put(gpa, "int", .{ .type = &int }, "An integer. Options: `min`, `max`.");
    try lib.put(gpa, "float", .{ .type = &float }, "A float. Integers are accepted and converted.");
    try lib.put(gpa, "number", .{ .type = &number }, "An integer or a float.");
    try lib.put(gpa, "void", .{ .type = &void_type }, "No value; for union fields without payload.");
    try lib.put(gpa, "type", .{ .type = &type_type }, "A type, like `types.string`. For parameters that take types.");
    try lib.put(gpa, "nothing", .{ .type = &nothing_type }, "No result: a function returning nothing can only be called in a `use` directive, like `use std.config{ ... }`.");
    try lib.put(gpa, "list", .{ .function = &list_fn }, "`list(T)`: a list of `T`.");
    try lib.put(gpa, "optional", .{ .function = &optional_fn }, "`optional(T)`: `T` or null. Missing fields are null.");
    try lib.put(gpa, "enum", .{ .function = &enum_fn }, "`enum(.a, .b)`: one of the enum literals.");
    try lib.put(gpa, "struct", .{ .function = &struct_fn }, "`struct{ name: T, ... }`: an object with these fields.");
    try lib.put(gpa, "union", .{ .function = &union_fn }, "`union{ a: T, b: types.void }`: an object with one of these fields, or `.b` for a field without payload.");
    try lib.put(gpa, "function", .{ .function = &function_fn }, "`function{ params: [T, ...], returns: T }`: a function value, e.g. a lambda `[x] => x * 2`.");
    try lib.put(gpa, "map", .{ .function = &map_fn }, "`map(T)`: an object with any field names whose values are `T`.");
    try lib.put(gpa, "DataSource", .{ .type = &data_source }, data_source.doc);
    try lib.put(gpa, "Execution", .{ .type = &execution }, execution.doc);
    try lib.put(gpa, "quantity", .{ .function = &quantity_fn }, "`quantity{ unit: std.units.pt }` or `quantity{ dimension: \"length\" }`: a number with a unit, converted into `unit`.");
    return lib;
}

const any: Type = .{ .kind = .any };
/// The type of values about which nothing is known.
pub const any_type = &any;
pub const string_type = &string;
pub const bool_type = &boolean;

/// A value standing for every value of `t`, to find out what an operation
/// on a value only known later gives (`x * 2` with `x: types.int`). Null if
/// `t` has no such value.
pub fn sample(t: *const Type) ?Value {
    return switch (t.kind) {
        .bool => .{ .bool = false },
        .string => .{ .string = "" },
        .int, .number => .{ .int = 1 },
        .float => .{ .float = 1 },
        else => null,
    };
}

/// The type of a value, as far as operators care.
pub fn typeOfValue(v: Value) *const Type {
    return switch (v) {
        .bool => &boolean,
        .string => &string,
        .int => &int,
        .float => &float,
        .unknown => |t| t,
        else => &any,
    };
}

/// Whether values of `actual` can be values of `expected`.
pub fn compatible(actual: *const Type, expected: *const Type) bool {
    if (actual.kind == .any or expected.kind == .any) return true;
    return switch (expected.kind) {
        .optional => |child| actual.kind == .optional or compatible(actual, child),
        .number => actual.kind == .int or actual.kind == .float or actual.kind == .number,
        .float => actual.kind == .float or actual.kind == .int,
        else => std.meta.activeTag(actual.kind) == std.meta.activeTag(expected.kind),
    };
}
const boolean: Type = .{ .kind = .bool };
const string: Type = .{ .kind = .string };
const int: Type = .{ .kind = .{ .int = .{} } };
const float: Type = .{ .kind = .float };
const number: Type = .{ .kind = .number };
const void_type: Type = .{ .kind = .void };
const type_type: Type = .{ .kind = .type };
const nothing_type: Type = .{ .kind = .nothing };
/// `types.type` and `types.nothing`, for signatures of builtin functions.
pub const type_of_types = &type_type;
pub const nothing = &nothing_type;

const list_fn: value_types.Function = .{ .call = makeList, .params = &.{&type_type}, .returns = &type_type };
const optional_fn: value_types.Function = .{ .call = makeOptional, .params = &.{&type_type}, .returns = &type_type };
const map_fn: value_types.Function = .{ .call = makeMap, .params = &.{&type_type}, .returns = &type_type };
const function_fn: value_types.Function = .{ .call = makeFunctionType, .params = &.{&function_options}, .returns = &type_type };
const list_of_types: Type = .{ .kind = .{ .list = &type_type } };
const optional_types: Type = .{ .kind = .{ .optional = &list_of_types } };
const optional_type: Type = .{ .kind = .{ .optional = &type_type } };
const function_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "params", .type = &optional_types, .doc = "The parameter types. Default: not checked." },
    .{ .name = "returns", .type = &optional_type, .doc = "The result type. Default: any value." },
} } };
const enum_fn: value_types.Function = .{ .call = makeEnum };
const struct_fn: value_types.Function = .{ .call = makeStruct };
const union_fn: value_types.Function = .{ .call = makeUnion };
const quantity_fn: value_types.Function = .{ .call = makeQuantity, .params = &.{&quantity_options}, .returns = &any };
const optional_any: Type = .{ .kind = .{ .optional = &any } };
const optional_string: Type = .{ .kind = .{ .optional = &string } };
const quantity_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "unit", .type = &optional_any, .doc = "The unit values are converted into, e.g. `std.units.pt`." },
    .{ .name = "dimension", .type = &optional_string, .doc = "What the quantity measures, e.g. `\"length\"`. Default: the unit's dimension." },
} } };

fn expectType(ctx: *Context, value: Value) Error!*const Type {
    const v = value.resolved();
    if (v != .type) return ctx.fail("expected a type, found {s}", .{v.kindName()});
    return v.type;
}

fn expectObject(ctx: *Context, args: []const Value) Error![]const Value.Field {
    try ctx.expectArgs(args, 1);
    const v = args[0].resolved();
    if (v != .object) return ctx.fail("expected an object, found {s}", .{v.kindName()});
    return v.object;
}

fn newType(ctx: *Context, t: Type) Error!Value {
    const result = try ctx.arena.create(Type);
    result.* = t;
    return .{ .type = result };
}

fn makeList(ctx: *Context, args: []const Value) Error!Value {
    try ctx.expectArgs(args, 1);
    return newType(ctx, .{ .kind = .{ .list = try expectType(ctx, args[0]) } });
}

fn makeFunctionType(ctx: *Context, args: []const Value) Error!Value {
    var f: @FieldType(Type.Kind, "function") = .{};
    for (try expectObject(ctx, args)) |field| {
        const v = field.value.resolved();
        if (std.mem.eql(u8, field.name, "params")) {
            if (v != .list) return ctx.fail("'params' must be a list of types, found {s}", .{v.kindName()});
            const params = try ctx.arena.alloc(*const Type, v.list.len);
            for (v.list, params) |item, *out| out.* = try expectType(ctx, item);
            f.params = params;
        } else if (std.mem.eql(u8, field.name, "returns")) {
            f.returns = try expectType(ctx, v);
        } else return ctx.fail("unknown option '{s}', expected 'params' or 'returns'", .{field.name});
    }
    return newType(ctx, .{ .kind = .{ .function = f } });
}

fn makeMap(ctx: *Context, args: []const Value) Error!Value {
    try ctx.expectArgs(args, 1);
    return newType(ctx, .{ .kind = .{ .map = try expectType(ctx, args[0]) } });
}

fn makeOptional(ctx: *Context, args: []const Value) Error!Value {
    try ctx.expectArgs(args, 1);
    return newType(ctx, .{ .kind = .{ .optional = try expectType(ctx, args[0]) } });
}

fn makeEnum(ctx: *Context, args: []const Value) Error!Value {
    // `enum(.a, .b)` or `enum([.a, .b])`
    const items = if (args.len == 1 and args[0] == .list) args[0].list else args;
    if (items.len == 0) return ctx.fail("an enum needs at least one value", .{});
    const names = try ctx.arena.alloc([]const u8, items.len);
    for (items, names) |item, *name| {
        if (item != .enum_literal) return ctx.fail("expected an enum literal like .name, found {s}", .{item.kindName()});
        name.* = item.enum_literal;
    }
    return newType(ctx, .{ .kind = .{ .@"enum" = names } });
}

fn fieldsOf(ctx: *Context, args: []const Value) Error![]const Type.Field {
    const object = try expectObject(ctx, args);
    const fields = try ctx.arena.alloc(Type.Field, object.len);
    for (object, fields) |f, *out| {
        const t = try expectType(ctx, f.value);
        out.* = .{ .name = f.name, .type = t, .doc = if (f.doc.len != 0) f.doc else t.doc };
    }
    return fields;
}

fn makeStruct(ctx: *Context, args: []const Value) Error!Value {
    return newType(ctx, .{ .kind = .{ .@"struct" = try fieldsOf(ctx, args) } });
}

fn makeUnion(ctx: *Context, args: []const Value) Error!Value {
    return newType(ctx, .{ .kind = .{ .@"union" = try fieldsOf(ctx, args) } });
}

fn makeQuantity(ctx: *Context, args: []const Value) Error!Value {
    var q: @FieldType(Type.Kind, "quantity") = .{};
    for (try expectObject(ctx, args)) |f| {
        const v = f.value.resolved();
        if (std.mem.eql(u8, f.name, "unit")) {
            if (v != .unit) return ctx.fail("'unit' must be a unit like std.units.pt, found {s}", .{v.kindName()});
            q.unit = v.unit;
        } else if (std.mem.eql(u8, f.name, "dimension")) {
            q.dimension = try ctx.string(v);
        } else return ctx.fail("unknown option '{s}', expected 'unit' or 'dimension'", .{f.name});
    }
    if (q.unit) |u| {
        if (q.dimension) |d| if (!std.mem.eql(u8, d, u.dimension)) return ctx.fail("unit '{s}' is a {s}, not a {s}", .{ u.name, u.dimension, d });
        q.dimension = u.dimension;
    }
    return newType(ctx, .{ .kind = .{ .quantity = q } });
}

/// `T{ default: ..., doc: "...", min: 1, max: 9 }`: a copy of `base` with options.
/// Called by the evaluator when a type is called.
pub fn refine(ctx: *Context, base: *const Type, args: []const Value) Error!Value {
    var t = base.*;
    for (try expectObject(ctx, args)) |f| {
        if (std.mem.eql(u8, f.name, "default")) {
            t.default = f.value;
        } else if (std.mem.eql(u8, f.name, "doc")) {
            t.doc = try ctx.string(f.value);
        } else if ((std.mem.eql(u8, f.name, "min") or std.mem.eql(u8, f.name, "max")) and t.kind == .int) {
            const v = f.value.resolved();
            if (v != .int) return ctx.fail("'{s}' must be an integer, found {s}", .{ f.name, v.kindName() });
            if (f.name[1] == 'i') t.kind.int.min = v.int else t.kind.int.max = v.int;
        } else {
            return ctx.fail("'{s}' is not an option of {s}", .{ f.name, describe(base) });
        }
    }
    return newType(ctx, t);
}

/// The options of refining `t` (`T{ ... }`) as a struct type, for editors.
pub fn refineOptions(arena: Allocator, t: *const Type) Allocator.Error!*const Type {
    var fields: std.ArrayList(Type.Field) = .empty;
    const optional_self = try arena.create(Type);
    optional_self.* = .{ .kind = .{ .optional = t } };
    try fields.append(arena, .{ .name = "default", .type = optional_self, .doc = "The value used when a field of this type is missing." });
    try fields.append(arena, .{ .name = "doc", .type = &optional_string, .doc = "The documentation, shown by editors." });
    if (t.kind == .int) {
        try fields.append(arena, .{ .name = "min", .type = &optional_int, .doc = "The smallest allowed value." });
        try fields.append(arena, .{ .name = "max", .type = &optional_int, .doc = "The largest allowed value." });
    }
    const result = try arena.create(Type);
    result.* = .{ .kind = .{ .@"struct" = fields.items } };
    return result;
}

const optional_int: Type = .{ .kind = .{ .optional = &int } };

/// "an integer", "a list", ... for messages.
pub fn describe(t: *const Type) []const u8 {
    if (t.name.len != 0) return t.name;
    return switch (t.kind) {
        .any => "any value",
        .bool => "a bool",
        .string => "a string",
        .int => "an integer",
        .float => "a float",
        .number => "a number",
        .@"enum" => "an enum literal",
        .list => "a list",
        .optional => "an optional value",
        .@"struct" => "an object",
        .@"union" => "an object with one field",
        .quantity => "a quantity",
        .void => "no value",
        .type => "a type",
        .nothing => "nothing",
        .function => "a function",
        .decl => "a decl literal call",
        .map => "an object",
    };
}

/// `.file("path")`: where data comes from.
pub const data_source: Type = .{
    .name = "DataSource",
    .doc = "Where data comes from: `.file(\"path\")`.",
    .kind = .{ .decl = .{ .options = &.{
        .{ .name = "file", .params = &.{&string}, .doc = "A file, relative to the document that names it." },
    } } },
};

/// A part of a `.shell(...)` command: a string, a number or `.arg(n)`.
pub const shell_part: Type = .{
    .name = "ShellPart",
    .kind = .{ .decl = .{
        .options = &.{
            .{ .name = "arg", .params = &.{&int}, .doc = "The n-th argument of the call, counting from 0. Strings are passed as they are, lists and objects as JSON." },
        },
        .other = &any,
    } },
};

/// `.shell(...)` or a function value: how a declared function runs.
pub const execution: Type = .{
    .name = "Execution",
    .doc = "How a library function runs: `.shell(\"cmd\", .arg(0), ...)` or a function value (e.g. from another library).",
    .kind = .{ .decl = .{
        .options = &.{
            .{ .name = "shell", .params = &.{&shell_part}, .variadic = true, .doc = "Runs a command. Parts are strings, numbers or `.arg(n)` for the n-th argument; the output is the result." },
        },
        .other = &any,
    } },
};

// ---------------------------------------------------------------------------
// Schema files

/// The root type described by an evaluated schema document: a struct with
/// the document's fields. A schema document whose root is a type (e.g. a
/// list document) is not supported yet.
pub fn fromDocument(arena: Allocator, value: Value, message: *[]const u8) (Allocator.Error || error{InvalidSchema})!*const Type {
    const root = value.resolved();
    if (root != .object) {
        message.* = try std.fmt.allocPrint(arena, "a schema must be an object of types, found {s}", .{root.kindName()});
        return error.InvalidSchema;
    }
    const fields = try arena.alloc(Type.Field, root.object.len);
    for (root.object, fields) |f, *out| {
        const v = f.value.resolved();
        if (v != .type) {
            message.* = try std.fmt.allocPrint(arena, "schema field '{s}' must be a type, found {s}", .{ f.name, v.kindName() });
            return error.InvalidSchema;
        }
        out.* = .{ .name = f.name, .type = v.type, .doc = if (f.doc.len != 0) f.doc else v.type.doc };
    }
    const result = try arena.create(Type);
    result.* = .{ .kind = .{ .@"struct" = fields } };
    return result;
}

/// Parses, resolves and evaluates a schema file. On failure, `message` says
/// why (with `name:line:column` for errors in the file).
pub fn load(
    arena: Allocator,
    source: [:0]const u8,
    name: []const u8,
    libraries: []const Library.Named,
    message: *[]const u8,
) (Allocator.Error || error{InvalidSchema})!*const Type {
    const tree = try arena.create(Ast);
    tree.* = try Ast.parse(arena, source);
    if (tree.errors.len != 0) {
        var w: std.Io.Writer.Allocating = .init(arena);
        tree.renderError(tree.errors[0], &w.writer) catch return error.OutOfMemory;
        return fail(arena, tree, name, tree.errors[0].token, w.written(), message);
    }
    const sema = try arena.create(Sema);
    sema.* = try Sema.analyze(arena, tree, .{ .libraries = libraries });
    if (sema.errors.len != 0) {
        var w: std.Io.Writer.Allocating = .init(arena);
        sema.renderError(sema.errors[0], &w.writer) catch return error.OutOfMemory;
        return fail(arena, tree, name, sema.errors[0].token, w.written(), message);
    }
    const result = try Eval.evaluate(arena, tree, sema, .{ .libraries = libraries });
    if (result.errors.len != 0) return fail(arena, tree, name, result.errors[0].token, result.errors[0].message, message);
    return fromDocument(arena, result.value, message);
}

fn fail(arena: Allocator, tree: *const Ast, name: []const u8, token: Ast.TokenIndex, text: []const u8, message: *[]const u8) (Allocator.Error || error{InvalidSchema}) {
    const loc = tree.tokenLocation(token);
    message.* = try std.fmt.allocPrint(arena, "{s}:{d}:{d}: {s}", .{ name, loc.line + 1, loc.column + 1, text });
    return error.InvalidSchema;
}

// ---------------------------------------------------------------------------
// Checking

pub const Issue = struct {
    path: []const Ast.PathSegment,
    message: []const u8,
};

/// Checks `value` against `t`. Returns the value with defaults filled in
/// and quantities converted; problems are added to `issues`.
pub fn check(arena: Allocator, value: Value, t: *const Type, issues: *std.ArrayList(Issue)) Allocator.Error!Value {
    var c: Checker = .{ .arena = arena, .issues = issues };
    return c.check(value, t);
}

const Checker = struct {
    arena: Allocator,
    issues: *std.ArrayList(Issue),
    path: std.ArrayList(Ast.PathSegment) = .empty,

    fn issue(c: *Checker, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try c.issues.append(c.arena, .{
            .path = try c.arena.dupe(Ast.PathSegment, c.path.items),
            .message = try std.fmt.allocPrint(c.arena, fmt, args),
        });
    }

    fn mismatch(c: *Checker, t: *const Type, found: Value) Allocator.Error!Value {
        try c.issue("expected {s}, found {s}", .{ describe(t), found.kindName() });
        return found;
    }

    fn check(c: *Checker, raw: Value, t: *const Type) Allocator.Error!Value {
        const v = raw.resolved();
        // Only known when the program runs: nothing to check yet.
        if (v == .unknown) return v;
        switch (t.kind) {
            .any => return v,
            .bool => return if (v == .bool) v else c.mismatch(t, v),
            .string => return if (v == .string) v else c.mismatch(t, v),
            .int => |range| {
                if (v != .int) return c.mismatch(t, v);
                if (range.min) |min| if (v.int < min) try c.issue("{d} is less than the minimum {d}", .{ v.int, min });
                if (range.max) |max| if (v.int > max) try c.issue("{d} is more than the maximum {d}", .{ v.int, max });
                return v;
            },
            .float => return switch (v) {
                .int => |i| .{ .float = @floatFromInt(i) },
                .float => v,
                else => c.mismatch(t, v),
            },
            .number => return if (v == .int or v == .float) v else c.mismatch(t, v),
            .@"enum" => |names| {
                const name = switch (v) {
                    .enum_literal, .string => |s| s,
                    else => return c.mismatch(t, v),
                };
                for (names) |allowed| if (std.mem.eql(u8, allowed, name)) return .{ .enum_literal = allowed };
                var list: std.Io.Writer.Allocating = .init(c.arena);
                for (names, 0..) |allowed, i| list.writer.print("{s}.{s}", .{ if (i == 0) "" else ", ", allowed }) catch return error.OutOfMemory;
                try c.issue("'.{s}' is not one of {s}", .{ name, list.written() });
                return v;
            },
            .list => |element| {
                if (v != .list) return c.mismatch(t, v);
                const items = try c.arena.alloc(Value, v.list.len);
                for (v.list, items, 0..) |item, *out, i| {
                    try c.path.append(c.arena, .{ .index = i });
                    out.* = try c.check(item, element);
                    _ = c.path.pop();
                }
                return .{ .list = items };
            },
            .optional => |inner| return if (v == .null) v else c.check(v, inner),
            .@"struct" => |fields| {
                if (v != .object) return c.mismatch(t, v);
                for (v.object) |f| {
                    for (fields) |field| {
                        if (std.mem.eql(u8, field.name, f.name)) break;
                    } else {
                        try c.path.append(c.arena, .{ .field = f.name });
                        try c.issue("unknown field '{s}'", .{f.name});
                        _ = c.path.pop();
                    }
                }
                // The result has the schema's field order.
                var out: std.ArrayList(Value.Field) = .empty;
                for (fields) |field| {
                    const present = for (v.object) |f| {
                        if (std.mem.eql(u8, f.name, field.name)) break f;
                    } else null;
                    if (present) |f| {
                        try c.path.append(c.arena, .{ .field = f.name });
                        try out.append(c.arena, .{ .name = f.name, .value = try c.check(f.value, field.type), .doc = f.doc });
                        _ = c.path.pop();
                    } else if (field.type.default) |default| {
                        try out.append(c.arena, .{ .name = field.name, .value = default });
                    } else if (field.type.kind == .optional) {
                        try out.append(c.arena, .{ .name = field.name, .value = .null });
                    } else {
                        try c.issue("missing field '{s}'", .{field.name});
                    }
                }
                return .{ .object = out.items };
            },
            .@"union" => |fields| {
                if (v == .enum_literal) {
                    for (fields) |field| {
                        if (field.type.kind == .void and std.mem.eql(u8, field.name, v.enum_literal)) return v;
                    }
                    try c.issue("'.{s}' is not a field without payload", .{v.enum_literal});
                    return v;
                }
                if (v != .object) return c.mismatch(t, v);
                if (v.object.len != 1) {
                    try c.issue("expected an object with exactly one field, found {d} fields", .{v.object.len});
                    return v;
                }
                const f = v.object[0];
                for (fields) |field| {
                    if (!std.mem.eql(u8, field.name, f.name)) continue;
                    try c.path.append(c.arena, .{ .field = f.name });
                    defer _ = c.path.pop();
                    const fields_out = try c.arena.alloc(Value.Field, 1);
                    fields_out[0] = .{ .name = f.name, .value = try c.check(f.value, field.type), .doc = f.doc };
                    return .{ .object = fields_out };
                }
                try c.issue("unknown field '{s}'", .{f.name});
                return v;
            },
            .quantity => |q| {
                if (v != .quantity) return c.mismatch(t, v);
                const unit = v.quantity.unit;
                if (q.dimension) |dimension| if (!std.mem.eql(u8, dimension, unit.dimension)) {
                    try c.issue("expected a {s}, found '{s}' which is a {s}", .{ dimension, unit.name, unit.dimension });
                    return v;
                };
                const target = q.unit orelse return v;
                if (target == unit) return v;
                const n: f64 = switch (v.quantity.number) {
                    .int => |i| @floatFromInt(i),
                    .float => |f| f,
                };
                const converted = Unit.convert(n, unit, target) orelse {
                    try c.issue("cannot convert '{s}' into '{s}' (a unit has no factor)", .{ unit.name, target.name });
                    return v;
                };
                return .{ .quantity = .{ .number = .{ .float = converted }, .unit = target } };
            },
            .void => {
                if (v == .null or (v == .object and v.object.len == 0)) return .null;
                return c.mismatch(t, v);
            },
            .type => return if (v == .type) v else c.mismatch(t, v),
            .function => |f| {
                if (v != .function) return c.mismatch(t, v);
                if (f.params != null and v.function.params != null and f.params.?.len != v.function.params.?.len) {
                    try c.issue("expected a function with {d} parameter(s), found {d}", .{ f.params.?.len, v.function.params.?.len });
                }
                return v;
            },
            .nothing => return .null,
            .decl => |d| {
                if (v == .decl_call) for (d.options) |option| {
                    if (!std.mem.eql(u8, option.name, v.decl_call.name)) continue;
                    const args = v.decl_call.args;
                    const count_ok = if (option.variadic) args.len + 1 >= option.params.len else args.len == option.params.len;
                    if (!count_ok) {
                        try c.issue("'.{s}' expects {d} argument(s), found {d}", .{ option.name, option.params.len, args.len });
                        return v;
                    }
                    for (args, 0..) |arg, i| {
                        const param = option.params[@min(i, option.params.len - 1)];
                        try c.path.append(c.arena, .{ .index = i });
                        _ = try c.check(arg, param);
                        _ = c.path.pop();
                    }
                    return v;
                };
                if (d.other) |other| return c.check(v, other);
                var names: std.Io.Writer.Allocating = .init(c.arena);
                for (d.options, 0..) |option, i| names.writer.print("{s}.{s}(...)", .{ if (i == 0) "" else " or ", option.name }) catch return error.OutOfMemory;
                try c.issue("expected {s}, found {s}", .{ names.written(), v.kindName() });
                return v;
            },
            .map => |element| {
                if (v != .object) return c.mismatch(t, v);
                const fields = try c.arena.alloc(Value.Field, v.object.len);
                for (v.object, fields) |f, *out| {
                    try c.path.append(c.arena, .{ .field = f.name });
                    out.* = .{ .name = f.name, .value = try c.check(f.value, element), .doc = f.doc };
                    _ = c.path.pop();
                }
                return .{ .object = fields };
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const stdlib = @import("stdlib.zig");

const TestEnv = struct {
    arena: std.heap.ArenaAllocator,
    std_lib: Library,
    types_lib: Library,
    libraries: []const Library.Named,

    fn init(env: *TestEnv) !void {
        env.arena = .init(testing.allocator);
        env.std_lib = try stdlib.createStdLibrary(testing.allocator, .{});
        env.types_lib = try createTypesLibrary(testing.allocator);
        env.libraries = try env.arena.allocator().dupe(Library.Named, &.{
            .{ .name = "std", .library = &env.std_lib },
            .{ .name = "types", .library = &env.types_lib },
        });
    }

    fn deinit(env: *TestEnv) void {
        env.std_lib.deinit(testing.allocator);
        env.types_lib.deinit(testing.allocator);
        env.arena.deinit();
    }

    fn schema(env: *TestEnv, source: [:0]const u8) !*const Type {
        var message: []const u8 = "";
        return load(env.arena.allocator(), source, "schema.sdn", env.libraries, &message) catch |err| {
            std.debug.print("{s}\n", .{message});
            return err;
        };
    }

    /// Evaluates `source` and checks it; returns the issues as text.
    fn checkSource(env: *TestEnv, schema_type: *const Type, source: [:0]const u8) ![]const u8 {
        const a = env.arena.allocator();
        const tree = try a.create(Ast);
        tree.* = try Ast.parse(a, source);
        const sema = try Sema.analyze(a, tree, .{ .libraries = env.libraries });
        try testing.expectEqual(@as(usize, 0), sema.errors.len);
        const result = try Eval.evaluate(a, tree, &sema, .{ .libraries = env.libraries });
        try testing.expectEqual(@as(usize, 0), result.errors.len);
        var issues: std.ArrayList(Issue) = .empty;
        const checked = try check(a, result.value, schema_type, &issues);
        var out: std.Io.Writer.Allocating = .init(a);
        for (issues.items) |i| {
            if (i.path.len != 0) {
                try Ast.formatPath(i.path, &out.writer);
                try out.writer.writeAll(": ");
            }
            try out.writer.print("{s}\n", .{i.message});
        }
        if (issues.items.len == 0) {
            var report: @import("convert.zig").Report = .{ .arena = a };
            try @import("convert.zig").write(.json, checked, &out.writer, &report);
        }
        return out.written();
    }
};

const sample_schema =
    \\use types
    \\use std
    \\/// The name.
    \\name: types.string
    \\port: types.int{ min: 1, max: 65535, default: 8080 }
    \\ratio: types.float
    \\size: types.quantity{ unit: std.units.pt }
    \\mode: types.enum(.fast, .safe)
    \\tags: types.list(types.string){ default: [] }
    \\owner: types.optional(types.string)
    \\backend: types.union{ none: types.void, file: types.string }
    \\window: types.struct{ width: types.int, height: types.int }
;

test "check against a schema" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.schema(sample_schema);
    try testing.expectEqualStrings("The name.", s.kind.@"struct"[0].doc);

    try testing.expectEqualStrings(
        \\{
        \\  "name": "x",
        \\  "port": 8080,
        \\  "ratio": 1.0,
        \\  "size": { "value": 12, "unit": "pt" },
        \\  "mode": "safe",
        \\  "tags": [],
        \\  "owner": null,
        \\  "backend": "none",
        \\  "window": {
        \\    "width": 1,
        \\    "height": 2
        \\  }
        \\}
        \\
    , try env.checkSource(s,
        \\use std
        \\use pt: std.units.pt
        \\name: "x"
        \\ratio: 1
        \\size: 12pt
        \\mode: .safe
        \\backend: .none
        \\window{ width: 1, height: 2 }
    ));

    try testing.expectEqualStrings(
        \\extra: unknown field 'extra'
        \\missing field 'name'
        \\port: 0 is less than the minimum 1
        \\ratio: expected a float, found a string
        \\size: expected a quantity, found an integer
        \\mode: '.slow' is not one of .fast, .safe
        \\tags[1]: expected a string, found an integer
        \\backend: unknown field 'socket'
        \\window.depth: unknown field 'depth'
        \\window: missing field 'height'
        \\
    , try env.checkSource(s,
        \\port: 0
        \\ratio: "1"
        \\size: 12
        \\mode: .slow
        \\tags: ["a", 1]
        \\backend{ socket: "x" }
        \\window{ width: 1, depth: 3 }
        \\extra: 1
    ));
}

test "function types" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.schema(
        \\use types
        \\key: types.function{ params: [types.any], returns: types.string }
    );
    try testing.expectEqualStrings(
        \\key: expected a function with 1 parameter(s), found 2
        \\
    , try env.checkSource(s, "key: [a, b] => a"));
    try testing.expectEqualStrings(
        \\key: expected a function, found an integer
        \\
    , try env.checkSource(s, "key: 1"));
}

test "units convert by their factor" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena.allocator();
    const s = try env.schema("use types, use std, a: types.quantity{ unit: std.units.pt }, b: types.quantity{ dimension: \"length\" }");

    var tree = try Ast.parse(a, "use std, use inch: std.units.in, use px: std.units.px, a: 1inch, b: 3px");
    const sema = try Sema.analyze(a, &tree, .{ .libraries = env.libraries });
    const result = try Eval.evaluate(a, &tree, &sema, .{ .libraries = env.libraries });
    var issues: std.ArrayList(Issue) = .empty;
    const checked = try check(a, result.value, s, &issues);
    try testing.expectEqual(@as(usize, 0), issues.items.len);
    const q = checked.object[0].value.quantity;
    try testing.expectEqualStrings("pt", q.unit.name);
    try testing.expectApproxEqAbs(@as(f64, 72), q.number.float, 1e-9);
    // Only a dimension: the unit stays.
    try testing.expectEqualStrings("px", checked.object[1].value.quantity.unit.name);

    // Units without a factor can't be converted.
    const nofactor: Unit = .{ .name = "x", .dimension = "length" };
    try testing.expect(Unit.convert(1, &nofactor, q.unit) == null);
}

test "schema errors" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    var message: []const u8 = "";
    const a = env.arena.allocator();
    try testing.expectError(error.InvalidSchema, load(a, "use types, a: 1", "s.sdn", env.libraries, &message));
    try testing.expectEqualStrings("schema field 'a' must be a type, found an integer", message);
    try testing.expectError(error.InvalidSchema, load(a, "use types, a: types.int{ step: 2 }", "s.sdn", env.libraries, &message));
    try testing.expectEqualStrings("s.sdn:1:15: 'step' is not an option of an integer", message);
    try testing.expectError(error.InvalidSchema, load(a, "use types\na: types.list(1)", "s.sdn", env.libraries, &message));
    // `type` and `nothing` are types too.
    const s = try env.schema("use types, a: types.list(types.type), b: types.nothing");
    try testing.expect(s.kind.@"struct"[0].type.kind.list.kind == .type);
    try testing.expectEqualStrings("s.sdn:2:4: expected a type, found an integer", message);
}
