//! Schemas: the `types` library, schema files and checking values.
//!
//! A schema file is an SDN document whose fields are types:
//!
//!     use types
//!     use std
//!     /// The name shown in the title bar.
//!     name: types.string
//!     port: types.int{ min: 1, max: 65535 } orelse 8080
//!     size: types.quantity{ unit: std.units.pt }
//!     mode: types.enum(.fast, .safe)
//!     tags: types.list(types.string) orelse []
//!
//! Calling a type with an object refines it: `doc`, and `min` / `max` for
//! integers (`null` removes a limit). `T orelse value` gives a struct field
//! a default for when it is missing. `///` comments become the fields' docs.
//!
//! `check` checks a value against a type, fills in defaults and converts
//! quantities into the expected unit.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Sema = @import("Sema.zig");
const Eval = @import("Eval.zig");
const Module = @import("Module.zig");
const value_types = @import("Value.zig");
const Opaque = value_types.Opaque;
const Value = value_types.Value;
const Type = value_types.Type;
const Unit = value_types.Unit;
const Context = value_types.Context;
const Error = value_types.Error;

// ---------------------------------------------------------------------------
// The `types` library

pub fn createTypesLibrary(gpa: Allocator) Allocator.Error!Module {
    var lib: Module = .{ .doc = "Types for schemas and library files." };
    errdefer lib.deinit(gpa);
    try lib.put(gpa, "any", .{ .type = &.any }, "Any value.");
    try lib.put(gpa, "bool", .{ .type = &.bool }, "`true` or `false`.");
    try lib.put(gpa, "string", .{ .type = &.string }, "A string.");
    try lib.put(gpa, "int", .{ .type = &any_int }, "An integer. Options: `min`, `max`.");
    try lib.put(gpa, "float", .{ .type = &.float }, "A float. Integers are accepted and converted.");
    try lib.put(gpa, "number", .{ .type = &.number }, "An integer or a float.");
    try lib.put(gpa, "void", .{ .type = &.void }, "No value; for union fields without payload.");
    try lib.put(gpa, "type", .{ .type = &.type }, "A type, like `types.string`. For parameters that take types.");
    try lib.put(gpa, "nothing", .{ .type = &.nothing }, "No result: a function returning nothing can only be called in a `use` directive, like `use std.schema(...)`.");
    try lib.put(gpa, "list", .{ .function = &list_fn }, "`list(T)`: a list of `T`.");
    try lib.put(gpa, "optional", .{ .function = &optional_fn }, "`optional(T)`: `T` or null. Missing fields are null.");
    try lib.put(gpa, "enum", .{ .function = &enum_fn }, "`enum(.a, .b)`: one of the enum literals.");
    try lib.put(gpa, "struct", .{ .function = &struct_fn }, "`struct{ name: T, ... }`: an object with these fields.");
    try lib.put(gpa, "union", .{ .function = &union_fn }, "`union{ a: T, b: types.void }`: an object with one of these fields, or `.b` for a field without payload. With `explicit: false`, a value of one of the field types; the field is chosen by the value's type and the fields' inits can be used directly.");
    try lib.put(gpa, "function", .{ .function = &function_fn }, "`function{ params: [T, ...], returns: T }`: a function value, e.g. a lambda `[x] => x * 2`.");
    try lib.put(gpa, "map", .{ .function = &map_fn }, "`map(T)`: an object with any field names whose values are `T`.");
    try lib.put(gpa, "DataSource", .{ .type = &data_source }, data_source.doc);
    try lib.put(gpa, "quantity", .{ .function = &quantity_fn }, "`quantity{ unit: std.units.pt }` or `quantity{ dimension: \"length\" }`: a number with a unit, converted into `unit`.");
    return lib;
}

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
        .bool => &.bool,
        .string => &.string,
        .int => &any_int,
        .float => &.float,
        .unknown => |t| t,
        else => &.any,
    };
}

/// Whether values of `actual` can be values of `expected`.
pub fn compatible(actual: *const Type, expected: *const Type) bool {
    if (actual.kind == .any or expected.kind == .any) return true;
    if (expected.isImplicitUnion()) {
        if (actual == expected) return true;
        for (expected.kind.@"union") |f| if (compatible(actual, f.type)) return true;
        return false;
    }
    if (actual.isImplicitUnion()) {
        for (actual.kind.@"union") |f| if (compatible(f.type, expected)) return true;
        return false;
    }
    return switch (expected.kind) {
        .optional => |child| actual.kind == .optional or compatible(actual, child),
        .number => actual.kind == .int or actual.kind == .float or actual.kind == .number,
        .float => actual.kind == .float or actual.kind == .int,
        .@"opaque" => actual == expected or convertsFrom(expected, actual) or convertsTo(actual, expected),
        else => std.meta.activeTag(actual.kind) == std.meta.activeTag(expected.kind) or convertsTo(actual, expected),
    };
}

/// Whether the opaque type `t` has a `from` coercion for values of `from`.
fn convertsFrom(t: *const Type, from: *const Type) bool {
    for (t.kind.@"opaque".coercions) |c| if (c.kind == .from and compatible(from, c.type)) return true;
    return false;
}

/// Whether `t` is an opaque type with a `to` coercion into `into`.
fn convertsTo(t: *const Type, into: *const Type) bool {
    if (t.kind != .@"opaque") return false;
    for (t.kind.@"opaque".coercions) |c| if (c.kind == .to and c.type.sameAs(into)) return true;
    return false;
}

const list_fn: value_types.Function = .{ .call = makeList, .params = &.{&.type}, .returns = &.type };
const optional_fn: value_types.Function = .{ .call = makeOptional, .params = &.{&.type}, .returns = &.type };
const map_fn: value_types.Function = .{ .call = makeMap, .params = &.{&.type}, .returns = &.type };
const function_fn: value_types.Function = .{ .call = makeFunctionType, .params = &.{&function_options}, .returns = &.type };
const list_of_types: Type = .{ .kind = .{ .list = &.type } };
const optional_types: Type = .{ .kind = .{ .optional = &list_of_types } };
const optional_type: Type = .{ .kind = .{ .optional = &.type } };
const function_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "params", .type = &optional_types, .doc = "The parameter types. Default: not checked." },
    .{ .name = "returns", .type = &optional_type, .doc = "The result type. Default: any value." },
} } };
const enum_fn: value_types.Function = .{ .call = makeEnum };
const struct_fn: value_types.Function = .{ .call = makeStruct };
const union_fn: value_types.Function = .{ .call = makeUnion };
const quantity_fn: value_types.Function = .{ .call = makeQuantity, .params = &.{&quantity_options}, .returns = &.any };
const optional_any: Type = .optional(&.any);
const optional_string: Type = .optional(&.string);
/// An integer without limits. A global, because `&.int(.{})` in a function
/// would point to a temporary on the stack.
const any_int: Type = .int(.{});
const optional_int: Type = .optional(&any_int);
const quantity_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "unit", .type = &optional_any, .doc = "The unit values are converted into, e.g. `std.units.pt`." },
    .{ .name = "dimension", .type = &optional_string, .doc = "What the quantity measures, e.g. `\"length\"`. Default: the unit's dimension." },
} } };

fn newType(ctx: *Context, t: Type) Error!Value {
    const result = try ctx.arena.create(Type);
    result.* = t;
    return .{ .type = result };
}

fn makeList(ctx: *Context, args: []const Value) Error!Value {
    const tp = try ctx.expectSingleArg(*const Type, args);
    return newType(ctx, .list(tp));
}

fn makeFunctionType(ctx: *Context, args: []const Value) Error!Value {
    const arg = try ctx.expectSingleArg(struct {
        params: ?[]const Value = null,
        returns: ?*const Type = null,
    }, args);
    var f: Type.FunctionOptions = .{};
    f.returns = arg.returns;
    if (arg.params) |param_list| {
        const params = try ctx.arena.alloc(*const Type, param_list.len);
        for (param_list, params) |item, *out| out.* = try ctx.expectType(item);
        f.params = params;
    }
    return newType(ctx, .{ .kind = .{ .function = f } });
}

fn makeMap(ctx: *Context, args: []const Value) Error!Value {
    const tp = try ctx.expectSingleArg(*const Type, args);
    return newType(ctx, .map(tp));
}

fn makeOptional(ctx: *Context, args: []const Value) Error!Value {
    const tp = try ctx.expectSingleArg(*const Type, args);
    return newType(ctx, .optional(tp));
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
    return newType(ctx, .@"enum"(names));
}

/// The field `name` declared by `value`: a type, or `T orelse default`.
/// Null if `value` is neither.
pub fn fieldOf(name: []const u8, doc: []const u8, value: Value) ?Type.Field {
    return switch (value.resolved()) {
        .type => |t| .{ .name = name, .type = t, .doc = if (doc.len != 0) doc else t.doc },
        .field_type => |f| .{ .name = name, .type = f.type, .default = f.default, .doc = if (doc.len != 0) doc else f.type.doc },
        else => null,
    };
}

fn fieldsOf(ctx: *Context, val: Value, allow_defaults: bool) Error![]const Type.Field {
    const object = try ctx.expectObject(val);
    const fields = try ctx.arena.alloc(Type.Field, object.len);
    for (object, fields) |f, *out| {
        const v = f.value.resolved();
        if (v == .field_type and !allow_defaults) return ctx.fail("'{s}': union fields can't have defaults", .{f.name});
        out.* = fieldOf(f.name, f.doc, v) orelse return ctx.fail("'{s}' must be a type, found {s}", .{ f.name, v.kindName() });
    }
    return fields;
}

fn makeStruct(ctx: *Context, args: []const Value) Error!Value {
    const fields = try fieldsOf(ctx, try ctx.expectSingleArgValue(args), true);
    return newType(ctx, .@"struct"("", fields));
}

fn makeUnion(ctx: *Context, args: []const Value) Error!Value {
    // `explicit: false` is an option, not a field: fields are types.
    const object = try ctx.expectObject(try ctx.expectSingleArgValue(args));
    var explicit = true;
    var field_values: std.ArrayList(Value.Field) = .empty;
    for (object) |f| {
        const v = f.value.resolved();
        if (std.mem.eql(u8, f.name, "explicit") and v == .bool) {
            explicit = v.bool;
            continue;
        }
        try field_values.append(ctx.arena, f);
    }
    const fields = try fieldsOf(ctx, .{ .object = field_values.items }, false);
    if (explicit) return newType(ctx, .@"union"("", fields));
    if (implicitConflict(fields)) |conflict| return ctx.fail("{s}", .{try conflict.message(ctx.arena, fields)});
    return newType(ctx, .implicitUnion("", fields));
}

// ---------------------------------------------------------------------------
// Implicit unions (`explicit: false`)

/// What values a member of an implicit union takes; no two members may take
/// the same.
const Shape = enum { bool, string, number, list, object, enum_literal, quantity, type, function, @"opaque", invalid };

fn shapeOf(t: *const Type) Shape {
    return switch (t.kind) {
        .bool => .bool,
        .string => .string,
        .int, .float, .number => .number,
        .list => .list,
        .@"struct", .map => .object,
        .@"union" => if (t.explicit) .object else .invalid,
        .@"enum" => .enum_literal,
        .quantity => .quantity,
        .type => .type,
        .function => .function,
        .@"opaque" => .@"opaque",
        .any, .optional, .void, .nothing => .invalid,
    };
}

/// Why the fields can't form an implicit union.
pub const Conflict = struct {
    first: usize,
    /// Equal to `first`: that field's type can't be a member.
    second: usize,
    /// The init (or enum literal) both fields have, if that is the conflict.
    init: []const u8 = "",

    pub fn message(c: Conflict, arena: Allocator, fields: []const Type.Field) Allocator.Error![]const u8 {
        const a = fields[c.first];
        const b = fields[c.second];
        if (c.first == c.second) return std.fmt.allocPrint(arena, "'{s}': {s} can't be a field of a union with `explicit: false` (the field is chosen by the value)", .{ a.name, describe(a.type) });
        if (c.init.len != 0) return std.fmt.allocPrint(arena, "'{s}' and '{s}' both have '.{s}'; with `explicit: false` it must name one field", .{ a.name, b.name, c.init });
        return std.fmt.allocPrint(arena, "'{s}' and '{s}' take the same kind of value ({s}); with `explicit: false` the field is chosen by the value", .{ a.name, b.name, describe(b.type) });
    }
};

/// Null if `fields` can form an implicit union: each takes a different kind
/// of value, and no two share an init or enum literal name. Also works at
/// comptime.
pub fn implicitConflict(fields: []const Type.Field) ?Conflict {
    for (fields, 0..) |f, i| {
        const shape = shapeOf(f.type);
        if (shape == .invalid) return .{ .first = i, .second = i };
        for (fields[0..i], 0..) |other, j| {
            if (shapeOf(other.type) == shape and (shape != .@"opaque" or other.type == f.type)) return .{ .first = j, .second = i };
            for (f.type.decls) |init| if (other.type.findInitDecl(init.name) != null or hasEnumName(other.type, init.name)) {
                return .{ .first = j, .second = i, .init = init.name };
            };
            if (f.type.kind == .@"enum") for (f.type.kind.@"enum") |name| if (other.type.findInitDecl(name) != null) {
                return .{ .first = j, .second = i, .init = name };
            };
        }
    }
    return null;
}

fn hasEnumName(t: *const Type, name: []const u8) bool {
    if (t.kind != .@"enum") return false;
    for (t.kind.@"enum") |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn shapeOfValue(v: Value) ?Shape {
    return switch (v) {
        .bool => .bool,
        .string => .string,
        .int, .float => .number,
        .list => .list,
        .object, .@"union" => .object,
        .enum_literal => .enum_literal,
        .quantity => .quantity,
        .type => .type,
        .function => .function,
        .@"opaque" => .@"opaque",
        else => null,
    };
}

/// Whether a value of the type `t` (from `shapeOf`) takes `v`.
fn takes(t: *const Type, v: Value) bool {
    const wanted = shapeOfValue(v) orelse return false;
    if (shapeOf(t) == wanted) return wanted != .@"opaque" or t == v.@"opaque".typePtr();
    // Strings also name enum values; `.tag` a field of an explicit union.
    return switch (v) {
        .string => t.kind == .@"enum",
        .enum_literal => t.kind == .@"enum" or (t.kind == .@"union" and t.explicit),
        else => false,
    };
}

/// The field of an implicit union that takes `value`, or null. A field of
/// the value's kind first, then an opaque field that converts from it.
pub fn memberFor(fields: []const Type.Field, value: Value) ?*const Type.Field {
    const v = value.resolved();
    for (fields) |*f| if (shapeOfValue(v) != null and shapeOf(f.type) == shapeOfValue(v).? and takes(f.type, v)) return f;
    for (fields) |*f| if (takes(f.type, v)) return f;
    for (fields) |*f| if (coercionFor(f.type, v) != null) return f;
    return null;
}

/// How `value` converts into `t`: a `from` coercion of the opaque type `t`
/// for the value's kind, or a `to` coercion of an opaque value for `t`.
/// Null if it needs none (already of type `t`) or there is none.
pub fn coercionFor(t: *const Type, value: Value) ?*const Opaque.Coercion {
    const v = value.resolved();
    if (v == .@"opaque") {
        if (v.@"opaque".typePtr() == t) return null;
        for (v.@"opaque".info().coercions) |*c| if (c.kind == .to and c.type.sameAs(t)) return c;
    }
    if (t.kind != .@"opaque") return null;
    for (t.kind.@"opaque".coercions) |*c| {
        if (c.kind == .from and c.type != t and takes(c.type, v)) return c;
    }
    return null;
}

/// Converts `value` into `t` with `c` (from `coercionFor`). A `from`
/// coercion gets the value after it met the type it converts from. A
/// coercion of a library file gives a value of `t` known when the program
/// runs.
pub fn coerce(ctx: *Context, c: *const Opaque.Coercion, value: Value, t: *const Type) Error!Value {
    const input = if (c.kind == .from) try resolveInits(ctx, value, c.type, .fail) else value;
    var inner = ctx.*;
    inner.message = null;
    const result = c.coerce(&inner, input) catch |err| {
        ctx.message = inner.message;
        return err;
    };
    if (result == .unknown and result.unknown.kind == .any) return .{ .unknown = t };
    if (ctx.unknown_seen) |seen| if (!seen.* and !try ctx.isKnown(result)) {
        seen.* = true;
    };
    return result;
}

/// "a string or Source", for messages.
pub fn describeAlloc(arena: Allocator, t: *const Type) Allocator.Error![]const u8 {
    if (t.name.len != 0 or !t.isImplicitUnion()) return describe(t);
    var w: std.Io.Writer.Allocating = .init(arena);
    const fields = t.kind.@"union";
    for (fields, 0..) |f, i| {
        const sep = if (i == 0) "" else if (i + 1 == fields.len) " or " else ", ";
        w.writer.print("{s}{s}", .{ sep, describe(f.type) }) catch return error.OutOfMemory;
    }
    return w.written();
}

/// `T orelse default`: the type of a struct field with the value used when
/// the field is missing. Called by the evaluator. The default must be a `T`.
pub fn withDefault(ctx: *Context, t: *const Type, default: Value) Error!Value {
    var issues: std.ArrayList(Issue) = .empty;
    const checked = try check(ctx.arena, default, t, &issues);
    if (issues.items.len != 0) {
        var path: std.Io.Writer.Allocating = .init(ctx.arena);
        Ast.formatPath(issues.items[0].path, &path.writer) catch return error.OutOfMemory;
        const sep = if (path.written().len != 0) ": " else "";
        return ctx.fail("invalid default: {s}{s}{s}", .{ path.written(), sep, issues.items[0].message });
    }
    const value = try ctx.arena.create(Value);
    value.* = checked;
    const field = try ctx.arena.create(Type.Field);
    field.* = .{ .name = "", .type = t, .default = value };
    return .{ .field_type = field };
}

fn makeQuantity(ctx: *Context, args: []const Value) Error!Value {
    var q = try ctx.expectSingleArg(Type.QuantityOptions, args);
    if (q.unit) |u| {
        if (q.dimension) |d| if (!std.mem.eql(u8, d, u.dimension)) return ctx.fail("unit '{s}' is a {s}, not a {s}", .{ u.name, u.dimension, d });
        q.dimension = u.dimension;
    }
    return newType(ctx, .quantity(q));
}

/// `T{ default: ..., doc: "...", min: 1, max: 9 }`: a copy of `base` with options.
/// Called by the evaluator when a type is called.
pub fn refine(ctx: *Context, base: *const Type, args: []const Value) Error!Value {
    var t = base.*;
    switch (t.kind) {
        .int => |*i| {
            // Missing: unchanged; `null`: no limit.
            const arg = try ctx.expectSingleArg(struct {
                doc: ?[]const u8 = null,
                min: ??i64 = null,
                max: ??i64 = null,
            }, args);
            if (arg.doc) |doc| t.doc = doc;
            if (arg.min) |min| i.min = min;
            if (arg.max) |max| i.max = max;
        },
        else => {
            const arg = try ctx.expectSingleArg(struct {
                doc: ?[]const u8 = null,
            }, args);
            if (arg.doc) |doc| t.doc = doc;
        },
    }
    return newType(ctx, t);
}

/// The options of refining `t` (`T{ ... }`) as a struct type, for editors.
pub fn refineOptions(arena: Allocator, t: *const Type) Allocator.Error!*const Type {
    var fields: std.ArrayList(Type.Field) = .empty;
    try fields.append(arena, .{ .name = "doc", .type = &optional_string, .doc = "The documentation, shown by editors." });
    if (t.kind == .int) {
        try fields.append(arena, .{ .name = "min", .type = &optional_int, .doc = "The smallest allowed value." });
        try fields.append(arena, .{ .name = "max", .type = &optional_int, .doc = "The largest allowed value." });
    }
    const result = try arena.create(Type);
    result.* = .@"struct"("", fields.items);
    return result;
}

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
        .@"union" => if (t.explicit) "a union value (`.name(value)`)" else "a value of one of the union's types",
        .quantity => "a quantity",
        .void => "no value",
        .type => "a type",
        .nothing => "nothing",
        .function => "a function",
        .@"opaque" => "an opaque value",
        .map => "an object",
    };
}

/// `.file("path")`: where data comes from. An opaque type; its value is
/// the path.
pub const data_source: Type = .@"opaque"(
    "DataSource",
    "Where data comes from: `.file(\"path\")`.",
    &.{
        .{
            .name = "file",
            .value = .{ .function = &file_fn },
            .doc = "`.file(\"path\")`: a file, relative to the document that names it.",
        },
    },
    .{
        .coercions = &.{
            .to(&.string, &sourceView),
        },
        .value_type = &.string,
    },
);

const file_fn: value_types.Function = .{ .call = makeFile, .params = &.{&.string}, .returns = &data_source };

const Source = struct {
    pub const sdn_type = &data_source;
    path: []const u8,
};

fn makeFile(ctx: *Context, args: []const Value) Error!Value {
    const path = try ctx.expectSingleArg([]const u8, args);
    const o = try ctx.makeOpaque(Source, .{ .path = path });
    return .{ .@"opaque" = o };
}

fn sourceView(_: *Context, val: Value) Error!Value {
    const source: *const Source = @ptrCast(@alignCast(val.@"opaque".userdata.?));
    return .{ .string = source.path };
}

/// The path of a `DataSource` value, or null if `value` isn't one.
pub fn sourcePath(value: Value) ?[]const u8 {
    const v = value.resolved();
    if (v != .@"opaque" or v.@"opaque".typePtr() != &data_source) return null;
    const source: *const Source = @ptrCast(@alignCast(v.@"opaque".userdata.?));
    return source.path;
}

/// Resolves pending inits in `value` against `t`, also inside lists,
/// objects and optionals: `{ a: .file("x") }` for `map(DataSource)`.
/// Everything else is left for the check.
pub fn resolveInits(ctx: *Context, value: Value, t: *const Type, missing: Missing) Error!Value {
    if (try resolveInit(ctx, value, t, missing)) |created| return created;
    const v = value.resolved();
    if (coercionFor(t, v)) |c| return coerce(ctx, c, v, t);
    switch (t.kind) {
        .optional => |inner| return if (v == .null) v else resolveInits(ctx, v, inner, missing),
        .list => |item| if (v == .list) {
            const items = try ctx.arena.alloc(Value, v.list.len);
            for (v.list, items) |x, *out| out.* = try resolveInits(ctx, x, item, missing);
            return .{ .list = items };
        },
        .map => |item| if (v == .object) {
            const fields = try ctx.arena.dupe(Value.Field, v.object);
            for (fields) |*f| f.value = try resolveInits(ctx, f.value, item, missing);
            return .{ .object = fields };
        },
        .@"union" => |fields| if (!t.explicit) if (memberFor(fields, v)) |f|
            return resolveInits(ctx, v, f.type, missing),
        .@"struct" => |struct_fields| if (v == .object) {
            const fields = try ctx.arena.dupe(Value.Field, v.object);
            for (fields) |*f| for (struct_fields) |sf| {
                if (std.mem.eql(u8, sf.name, f.name))
                    f.value = try resolveInits(ctx, f.value, sf.type, missing);
            };
            return .{ .object = fields };
        },
        else => {},
    }
    return value;
}

/// Resolves `.name(args)` or `.name` against the inits of `t` (or of the
/// type inside an optional). Returns null if `value` isn't one of those or
/// `t` has no such init; a failing init call fails.
/// What to do with `.name(args)` when the type has no init `name`.
pub const Missing = enum {
    /// An error.
    fail,
    /// Leave it, e.g. for a Zig decl literal that `sdn.eval` resolves later.
    keep,
};

pub fn resolveInit(ctx: *Context, value: Value, t: *const Type, missing: Missing) Error!?Value {
    const name, const args: ?[]const Value = switch (value) {
        .init_call => |call| .{ call.name, call.args },
        .enum_literal => |name| .{ name, null },
        else => return null,
    };
    var target = t;
    while (target.kind == .optional) target = target.kind.optional;
    // Errors of this init point at where it is written, unless a nested
    // one already did.
    errdefer if (ctx.at == null and value == .init_call) {
        ctx.at = value.init_call.at;
    };
    const init = target.findInitDecl(name) orelse {
        // `.file("x")` for a field of an explicit union: `.name` alone
        // stays an enum literal (a field without payload).
        if (args != null and target.kind == .@"union" and target.explicit) {
            for (target.kind.@"union") |f| if (std.mem.eql(u8, f.name, name)) return try unionValue(ctx, f, args.?, missing);
        }
        // An enum literal may be a value of an enum type instead.
        if (args == null or missing == .keep) return null;
        if (target.isImplicitUnion()) return ctx.fail("none of {s} has an init '{s}'", .{ try describeAlloc(ctx.arena, target), name });
        if (target.kind == .@"union") return ctx.fail("the union has no field '{s}'", .{name});
        return ctx.fail("{s} has no init '{s}'", .{ describe(target), name });
    };
    if (init.value == .function) {
        const function = init.value.function;
        // Arguments meet their parameter types, like in a call:
        // `.file("x")` in `.run("gcc", .file("x"))`.
        const raw_args = args orelse &.{};
        const params = function.params orelse &.{};
        const call_args = if (function.params != null or function.rest != null) blk: {
            const resolved = try ctx.arena.dupe(Value, raw_args);
            for (resolved, 0..) |*arg, i| {
                const param = if (i < params.len) params[i] else function.rest orelse break;
                arg.* = try resolveInits(ctx, arg.*, param, .fail);
            }
            break :blk resolved;
        } else raw_args;
        return try convertResult(ctx, try ctx.callFunction(function, call_args), target, missing);
    }
    if (args != null) return ctx.fail("'{s}' of {s} is a constant, not a function", .{ name, describe(target) });
    return try convertResult(ctx, init.value, target, missing);
}

/// The result of an init of a type `target` converts from (or of a field
/// of an implicit union) converted into `target`.
fn convertResult(ctx: *Context, result: Value, target: *const Type, missing: Missing) Error!Value {
    if (result != .@"opaque") return result;
    return resolveInits(ctx, result, target, missing);
}

/// `.name(value)` for the field `f` of an explicit union; `.name()` for a
/// field without payload.
fn unionValue(ctx: *Context, f: Type.Field, args: []const Value, missing: Missing) Error!Value {
    const val = try ctx.arena.create(Value);
    if (f.type.kind == .void) {
        if (args.len != 0) return ctx.fail("'{s}' has no payload, use .{s}", .{ f.name, f.name });
        val.* = .null;
    } else {
        if (args.len != 1) return ctx.fail("expected 1 argument for '{s}', found {d}", .{ f.name, args.len });
        val.* = try resolveInits(ctx, args[0], f.type, missing);
    }
    return .{ .@"union" = .{ .name = f.name, .val = val } };
}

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
        out.* = fieldOf(f.name, f.doc, f.value) orelse {
            message.* = try std.fmt.allocPrint(arena, "schema field '{s}' must be a type, found {s}", .{ f.name, f.value.resolved().kindName() });
            return error.InvalidSchema;
        };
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
    libraries: []const Module.Named,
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
    const t = try fromDocument(arena, result.value, message);
    // Where the fields are declared, for go to definition.
    try annotateFields(arena, tree, sema, tree.rootItems(), t.kind.@"struct", name, 0);
    return t;
}

/// The source location of `token` in the file `path`.
pub fn sourceOf(arena: Allocator, tree: *const Ast, token: Ast.TokenIndex, path: []const u8) Allocator.Error!*const Type.Source {
    const loc = tree.tokenLocation(token);
    const source = try arena.create(Type.Source);
    source.* = .{ .path = path, .line = loc.line, .column = loc.column, .end_column = loc.column + @as(u32, @intCast(tree.tokenSlice(token).len)) };
    return source;
}

/// Records where the `fields` are declared: the field nodes in `items` with
/// the same names. Follows the type expressions into nested structs
/// (`types.struct{ ... }`, `types.optional(...)`, `T orelse x`, and names
/// bound with `use`).
pub fn annotateFields(
    arena: Allocator,
    tree: *const Ast,
    sema: *const Sema,
    items: []const Ast.Node.Index,
    fields: []const Type.Field,
    path: []const u8,
    depth: usize,
) Allocator.Error!void {
    if (depth > 16) return;
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    for (items) |item| {
        if (tags[item] != .field) continue;
        const name = tree.identifierName(main_tokens[item]);
        const field: *Type.Field = for (fields) |*f| {
            if (std.mem.eql(u8, f.name, name)) break @constCast(f);
        } else continue;
        if (field.source == null) field.source = try sourceOf(arena, tree, main_tokens[item], path);
        // Nested fields.
        var t = field.type;
        while (true) switch (t.kind) {
            .optional, .list, .map => |child| t = child,
            else => break,
        };
        const nested = switch (t.kind) {
            .@"struct", .@"union" => |f| f,
            else => continue,
        };
        const object = typeObjectNode(tree, sema, datas[item].lhs, 0) orelse continue;
        try annotateFields(arena, tree, sema, tree.containerItems(object), nested, path, depth + 1);
    }
}

/// The object literal that declares the fields of the type expression
/// `node`, e.g. `{ ... }` in `types.optional(types.struct{ ... }) orelse x`.
pub fn typeObjectNode(tree: *const Ast, sema: *const Sema, node: Ast.Node.Index, depth: usize) ?Ast.Node.Index {
    if (depth > 16 or node == 0) return null;
    const tags = tree.nodes.items(.tag);
    const data = tree.nodes.items(.data)[node];
    return switch (tags[node]) {
        .call_object => if (tags[data.rhs] == .object) data.rhs else null,
        .call => blk: {
            const call = tree.extraData(data.rhs, Ast.Node.Call);
            const args = tree.extraRange(call.args_start, call.args_end);
            break :blk if (args.len == 1) typeObjectNode(tree, sema, args[0], depth + 1) else null;
        },
        .binary, .grouped_expression, .use_expr => typeObjectNode(tree, sema, data.lhs, depth + 1),
        .identifier, .field_access => switch (sema.targets[node]) {
            .use, .field => |decl| typeObjectNode(tree, sema, tree.nodes.items(.data)[decl].lhs, depth + 1),
            else => null,
        },
        else => null,
    };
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
    /// Where it is, if more precise than `path`: an init call inside an
    /// argument (`.file()` in `.run(...)`).
    at: ?Value.SourceToken = null,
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
        var v = raw.resolved();
        // `.file("x")` meets its type here. In the editor, an init without
        // `is` gives a value only known when the program runs.
        if (v == .init_call or v == .enum_literal) {
            var ctx: Context = .{ .arena = c.arena };
            const created = resolveInit(&ctx, v, t, .fail) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CallFailed => {
                    try c.issue("{s}", .{ctx.message orelse "the init failed"});
                    c.issues.items[c.issues.items.len - 1].at = ctx.at;
                    return v;
                },
            };
            if (created) |new| v = new.resolved();
        }
        // Converted by the program: a string where a `Source` is expected.
        if (coercionFor(t, v)) |coercion| {
            var ctx: Context = .{ .arena = c.arena };
            v = (coerce(&ctx, coercion, v, t) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CallFailed => {
                    try c.issue("{s}", .{ctx.message orelse "the conversion failed"});
                    c.issues.items[c.issues.items.len - 1].at = ctx.at;
                    return v;
                },
            }).resolved();
        }
        // Only known when the program runs: only its type can be checked.
        if (v == .unknown) {
            if (!compatible(v.unknown, t)) try c.issue("expected {s}, found {s} (known when the program runs)", .{ try describeAlloc(c.arena, t), describe(v.unknown) });
            return v;
        }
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
                    } else if (field.default) |default| {
                        try out.append(c.arena, .{ .name = field.name, .value = default.* });
                    } else if (field.type.kind == .optional) {
                        try out.append(c.arena, .{ .name = field.name, .value = .null });
                    } else {
                        try c.issue("missing field '{s}'", .{field.name});
                    }
                }
                return .{ .object = out.items };
            },
            .@"union" => |fields| {
                if (!t.explicit) {
                    const member = memberFor(fields, v) orelse {
                        try c.issue("expected {s}, found {s}", .{ try describeAlloc(c.arena, t), v.kindName() });
                        return v;
                    };
                    return c.check(v, member.type);
                }
                switch (v) {
                    .enum_literal => |name| {
                        for (fields) |field| {
                            if (field.type.kind == .void and std.mem.eql(u8, field.name, name)) return v;
                        }
                        try c.issue("'.{s}' is not a field without payload", .{name});
                        return v;
                    },
                    .@"union" => |u| {
                        for (fields) |field| {
                            if (!std.mem.eql(u8, field.name, u.name)) continue;
                            try c.path.append(c.arena, .{ .field = u.name });
                            defer _ = c.path.pop();
                            const val = try c.arena.create(Value);
                            val.* = try c.check(u.val.*, field.type);
                            return .{ .@"union" = .{ .name = u.name, .val = val } };
                        }
                        try c.issue("unknown field '{s}'", .{u.name});
                        return v;
                    },
                    .object => |fs| {
                        if (fs.len != 1) {
                            try c.issue("expected an object with exactly one field, found {d} fields", .{v.object.len});
                            return v;
                        }
                        const f = fs[0];
                        for (fields) |field| {
                            if (!std.mem.eql(u8, field.name, f.name)) continue;
                            try c.path.append(c.arena, .{ .field = f.name });
                            defer _ = c.path.pop();
                            const val = try c.arena.create(Value);
                            val.* = try c.check(f.value, field.type);
                            return .{ .@"union" = .{ .name = f.name, .val = val } };
                        }
                        try c.issue("unknown field '{s}'", .{f.name});
                        return v;
                    },
                    else => return c.mismatch(t, v),
                }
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
            .@"opaque" => {
                if (v == .@"opaque" and v.@"opaque".typePtr() == t) return v;
                if (v == .init_call) {
                    try c.issue("{s} has no init '{s}'", .{ describe(t), v.init_call.name });
                    return v;
                }
                return c.mismatch(t, v);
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
    std_lib: Module,
    types_lib: Module,
    libraries: []const Module.Named,

    fn init(env: *TestEnv) !void {
        env.arena = .init(testing.allocator);
        env.std_lib = try stdlib.createStdLibrary(testing.allocator);
        env.types_lib = try createTypesLibrary(testing.allocator);
        env.libraries = try env.arena.allocator().dupe(Module.Named, &.{
            .{ .name = "std", .module = &env.std_lib },
            .{ .name = "types", .module = &env.types_lib },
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
    \\port: types.int{ min: 1, max: 65535 } orelse 8080
    \\ratio: types.float
    \\size: types.quantity{ unit: std.units.pt }
    \\mode: types.enum(.fast, .safe)
    \\tags: types.list(types.string) orelse []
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

test "refining integer limits" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.schema(
        \\use types
        \\use port: types.int{ min: 1, max: 9 }
        \\same: port{ doc: "Only the doc changes." }
        \\open: port{ max: null }
        \\none: port{ min: null, max: null }
    );
    const fields = s.kind.@"struct";
    // A missing option leaves the limit as it is, `null` removes it.
    try testing.expectEqual(Type.IntConstraints{ .min = 1, .max = 9 }, fields[0].type.kind.int);
    try testing.expectEqualStrings("Only the doc changes.", fields[0].doc);
    try testing.expectEqual(Type.IntConstraints{ .min = 1, .max = null }, fields[1].type.kind.int);
    try testing.expectEqual(Type.IntConstraints{}, fields[2].type.kind.int);
}

test "field defaults" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.schema(
        \\use types
        \\port: types.int{ min: 1 } orelse 80
        \\server: types.struct{ host: types.string orelse "localhost", tls: types.bool }
    );
    // The default belongs to the field, not to the type.
    try testing.expectEqual(@as(i64, 80), s.kind.@"struct"[0].default.?.int);
    try testing.expectEqual(Type.IntConstraints{ .min = 1 }, s.kind.@"struct"[0].type.kind.int);
    try testing.expectEqualStrings(
        \\{
        \\  "port": 80,
        \\  "server": {
        \\    "host": "localhost",
        \\    "tls": true
        \\  }
        \\}
        \\
    , try env.checkSource(s, "server{ tls: true }"));

    const a = env.arena.allocator();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidSchema, load(a, "use types, a: types.int{ min: 1 } orelse 0", "s.sdn", env.libraries, &message));
    try testing.expectEqualStrings("s.sdn:1:35: invalid default: 0 is less than the minimum 1", message);
    try testing.expectError(error.InvalidSchema, load(a, "use types, a: types.union{ x: types.int orelse 1 }", "s.sdn", env.libraries, &message));
    try testing.expectEqualStrings("s.sdn:1:15: 'x': union fields can't have defaults", message);
    // `orelse` on values keeps its meaning.
    _ = try env.schema("use types, use fallback: null orelse types.int, a: fallback");
}

test "inits meet their type in the check" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.schema("use types\nsrc: types.DataSource\nmore: types.map(types.DataSource)");
    // `.file(...)` becomes a DataSource; its value view is the path.
    try testing.expectEqualStrings(
        \\{
        \\  "src": "a.c",
        \\  "more": {
        \\    "b": "b.c"
        \\  }
        \\}
        \\
    , try env.checkSource(s, "src: .file(\"a.c\"), more{ b: .file(\"b.c\") }"));
    try testing.expectEqualStrings(
        \\src: DataSource has no init 'dir'
        \\more.b: expected DataSource, found a string
        \\
    , try env.checkSource(s, "src: .dir(\"a\"), more{ b: \"b.c\" }"));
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
    try testing.expectEqualStrings("s.sdn:1:15: unknown field 'step', expected 'doc', 'min' or 'max'", message);
    try testing.expectError(error.InvalidSchema, load(a, "use types\na: types.list(1)", "s.sdn", env.libraries, &message));
    // `type` and `nothing` are types too.
    const s = try env.schema("use types, a: types.list(types.type), b: types.nothing");
    try testing.expect(s.kind.@"struct"[0].type.kind.list.kind == .type);
    try testing.expectEqualStrings("s.sdn:2:4: expected a type, found an integer", message);
}

test "unions with explicit: false choose the field by the value" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.schema(
        \\use types
        \\args: types.list(types.union{ explicit: false, text: types.string, src: types.DataSource, n: types.int })
    );
    // `.file(...)` is an init of a field's type.
    try testing.expectEqualStrings(
        \\{
        \\  "args": [
        \\    "a",
        \\    "b.c",
        \\    3
        \\  ]
        \\}
        \\
    , try env.checkSource(s, "args: [\"a\", .file(\"b.c\"), 3]"));
    try testing.expectEqualStrings(
        \\args[0]: expected a string, DataSource or an integer, found a bool
        \\args[1]: none of a string, DataSource or an integer has an init 'dir'
        \\
    , try env.checkSource(s, "args: [true, .dir(\"x\")]"));

    // Fields must take different values and not share inits.
    var message: []const u8 = "";
    const a = env.arena.allocator();
    try testing.expectError(error.InvalidSchema, load(a, "use types, a: types.union{ explicit: false, x: types.int, y: types.float }", "s.sdn", env.libraries, &message));
    try testing.expect(std.mem.indexOf(u8, message, "'x' and 'y' take the same kind of value") != null);
    try testing.expectError(error.InvalidSchema, load(a, "use types, a: types.union{ explicit: false, x: types.DataSource, y: types.DataSource }", "s.sdn", env.libraries, &message));
    try testing.expectError(error.InvalidSchema, load(a, "use types, a: types.union{ explicit: false, x: types.optional(types.int) }", "s.sdn", env.libraries, &message));
    try testing.expect(std.mem.indexOf(u8, message, "'x': an optional value can't be a field") != null);
    try testing.expectError(error.InvalidSchema, load(a, "use types, a: types.union{ explicit: false, x: types.enum(.file), y: types.DataSource }", "s.sdn", env.libraries, &message));
    try testing.expect(std.mem.indexOf(u8, message, "both have '.file'") != null);
    // A field named `explicit` is still a field.
    const named = try env.schema("use types, a: types.union{ explicit: types.bool }");
    try testing.expectEqualStrings("explicit", named.kind.@"struct"[0].type.kind.@"union"[0].name);
}
