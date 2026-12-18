//! Runtime values of the SDN engine, and the types native functions use.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Module = @import("Module.zig");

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
    module: *const Module,
    unit: *const Unit,
    /// A value of an explicit union: `.name(value)` (or `{ name: value }`
    /// after the schema check). `val` is null for a field without payload.
    @"union": Union,
    /// `.name(args)` or `.name{ ... }` where the type isn't known yet: a
    /// call of the init `name` of the type the value meets later (a
    /// function parameter, the schema, or a Zig type in `sdn.eval`).
    init_call: *const InitCall,
    /// A value of an opaque type, created by a Zig library.
    @"opaque": *const Opaque,
    /// A type from the `types` library, used by schemas.
    type: *const Type,
    /// `T orelse default` in a schema: the type of a struct field and the
    /// value used when the field is missing. `name` is empty.
    field_type: *const Type.Field,
    /// A value of this type that is only known when the program runs, e.g.
    /// the result of a library function declared without `is`.
    unknown: *const Type,

    pub const Union = struct {
        name: []const u8,
        val: *const Value,
    };

    pub const InitCall = struct {
        name: []const u8,
        args: []const Value,
        /// Where it is written, if the evaluator made it: errors of the
        /// init point there.
        at: ?SourceToken = null,
    };

    /// A token of a parsed document: `tree` is the `*const Ast`, so a token
    /// from another file (a schema default, a library) isn't used in this one.
    pub const SourceToken = struct {
        tree: *const anyopaque,
        token: u32,

        /// The token if it is in `tree`.
        pub fn in(at: ?SourceToken, tree: *const anyopaque) ?u32 {
            const t = at orelse return null;
            return if (t.tree == tree) t.token else null;
        }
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

    /// A module with its own value stands for that value wherever a plain
    /// value is needed. Other values are returned unchanged.
    pub fn resolved(value: Value) Value {
        var v = value;
        while (v == .module) v = v.module.value orelse break;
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
            .module => "a module",
            .unit => "a unit",
            .@"union" => "a union",
            .init_call => "an init call without a known type",
            .@"opaque" => |o| if (o.typePtr().name.len != 0) o.typePtr().name else "an opaque value",
            .type => "a type",
            .field_type => "a type with a default",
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
    doc: []const u8 = "",
    /// The name of a named type like `DataSource`, used in messages.
    name: []const u8 = "",
    /// Ways to create a value of this type, used like Zig's decl literals:
    /// `.file("x")` where the type is expected, or `T.file("x")`. A function
    /// is called with the arguments; another value is a constant (`.default`).
    decls: []const Member = &.{},
    /// For unions: false means the value is one of the field types and the
    /// field is chosen by the value (`"x"` or `.file("x")`), not named
    /// (`{ string: "x" }`). The fields' inits are the union's inits.
    explicit: bool = true,

    /// An init or a method.
    pub const Member = struct {
        name: []const u8,
        value: Value,
        doc: []const u8 = "",
        /// Where it is declared, for types from library files.
        source: ?*const Source = null,
    };

    /// Where something is declared in an SDN file. 0-based; columns in bytes.
    pub const Source = struct {
        path: []const u8,
        line: u32,
        column: u32,
        end_column: u32,
    };

    pub fn findInitDecl(t: *const Type, name: []const u8) ?*const Member {
        for (t.decls) |*init| if (std.mem.eql(u8, init.name, name)) return init;
        if (t.isImplicitUnion()) for (t.kind.@"union") |f| {
            if (f.type.findInitDecl(name)) |init| return init;
        };
        // An opaque type converts from other types: their inits too
        // (`schema.resolveInit` converts the result).
        if (t.kind == .@"opaque") for (t.kind.@"opaque".coercions) |c| {
            if (c.kind != .from or c.type == t) continue;
            if (c.type.findInitDecl(name)) |init| return init;
        };
        return null;
    }

    /// The type that declares the init `name`: `t`, for a union chosen by
    /// the value the field type that has it, for an opaque type a type it
    /// converts from.
    pub fn initOwner(t: *const Type, name: []const u8) ?*const Type {
        for (t.decls) |init| if (std.mem.eql(u8, init.name, name)) return t;
        if (t.isImplicitUnion()) for (t.kind.@"union") |f| {
            if (f.type.initOwner(name)) |owner| return owner;
        };
        if (t.kind == .@"opaque") for (t.kind.@"opaque".coercions) |c| {
            if (c.kind != .from or c.type == t) continue;
            if (c.type.initOwner(name)) |owner| return owner;
        };
        return null;
    }

    /// The same type: the same pointer, or plain types of the same kind
    /// (`&.string` of a program and `types.string` of a library file).
    pub fn sameAs(a: *const Type, b: *const Type) bool {
        if (a == b) return true;
        return switch (a.kind) {
            .bool, .string, .float, .number, .void, .type, .any => std.meta.activeTag(a.kind) == std.meta.activeTag(b.kind),
            .int => |x| b.kind == .int and x.min == b.kind.int.min and x.max == b.kind.int.max,
            else => false,
        };
    }

    /// A union whose field is chosen by the value (`explicit: false`).
    pub fn isImplicitUnion(t: *const Type) bool {
        return t.kind == .@"union" and !t.explicit;
    }

    pub const any: Type = .{ .kind = .any };
    pub const nothing: Type = .{ .kind = .nothing };
    pub const @"type": Type = .{ .kind = .type };
    pub const @"bool": Type = .{ .kind = .bool };
    pub const string: Type = .{ .kind = .string };
    pub const float: Type = .{ .kind = .float };
    pub const number: Type = .{ .kind = .number };
    pub const @"void": Type = .{ .kind = .void };

    pub fn int(contraints: IntConstraints) Type {
        return .{ .kind = .{ .int = contraints } };
    }
    pub fn @"enum"(names: []const []const u8) Type {
        return .{ .kind = .{ .@"enum" = names } };
    }
    pub fn list(of: *const Type) Type {
        return .{ .kind = .{ .list = of } };
    }
    pub fn optional(of: *const Type) Type {
        return .{ .kind = .{ .optional = of } };
    }
    pub fn map(of: *const Type) Type {
        return .{ .kind = .{ .map = of } };
    }
    pub fn @"struct"(name: []const u8, fields: []const Field) Type {
        return .{
            .kind = .{ .@"struct" = fields },
            .name = name,
        };
    }
    pub fn @"union"(name: []const u8, fields: []const Field) Type {
        return .{
            .kind = .{ .@"union" = fields },
            .name = name,
        };
    }
    /// A union whose field is chosen by the value's type.
    pub fn implicitUnion(name: []const u8, fields: []const Field) Type {
        return .{
            .kind = .{ .@"union" = fields },
            .name = name,
            .explicit = false,
        };
    }
    pub fn quantity(opts: QuantityOptions) Type {
        return .{
            .kind = .{ .quantity = opts },
        };
    }
    pub fn function(opts: FunctionOptions) Type {
        return .{
            .kind = .{ .function = opts },
        };
    }

    pub const IntConstraints = struct { min: ?i64 = null, max: ?i64 = null };
    pub const QuantityOptions = struct { dimension: ?[]const u8 = null, unit: ?*const Unit = null };
    pub const FunctionOptions = struct { params: ?[]const *const Type = null, returns: ?*const Type = null };
    pub fn @"opaque"(name: []const u8, doc: []const u8, members: []const Member, behavior: Opaque.Info) Type {
        return .{ .kind = .{ .@"opaque" = behavior }, .name = name, .doc = doc, .decls = members };
    }
    pub const Kind = union(enum) {
        any,
        bool,
        string,
        int: IntConstraints,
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
        quantity: QuantityOptions,
        void,
        /// Values created by a Zig library; see `Opaque`.
        @"opaque": Opaque.Info,
        /// An object with any field names whose values have this type.
        map: *const Type,
        /// A type, e.g. `types.string` (for `types.list(T)` and friends).
        type,
        /// No value: a function returning nothing can only be called in a
        /// `use` directive, like `use std.schema(...)`.
        nothing,
        /// A function value, e.g. a lambda `[x] => x * 2`.
        function: FunctionOptions,
    };

    pub const Field = struct {
        name: []const u8,
        type: *const Type,
        default: ?*const Value = null,
        doc: []const u8 = "",
        /// Where it is declared, for types from schema or library files.
        source: ?*const Source = null,
    };
};

/// A value of an opaque type: data only the Zig library that created it can
/// read. Documents use it through the type's methods, its value view
/// (`p.name` reads `name` from the value) and its string format (`"$p"`).
pub const Opaque = struct {
    /// An opaque type. A pointer to the type, not to its `Info`, so a
    /// type can declare constants of itself: `.{ .@"opaque" = &.of(&t, null) }`
    /// inside `t`'s own declaration.
    type: *const Type,
    userdata: ?*anyopaque = null,

    /// A value of the opaque type `t`.
    pub fn of(t: *const Type, userdata: ?*anyopaque) Opaque {
        return .{ .type = t, .userdata = userdata };
    }

    /// Converts a value into the opaque type (`from`: a string where a
    /// `Source` is expected) or the opaque value into another type (`to`:
    /// the value view, `"$x"`, a parameter of that type).
    pub const Coercion = struct {
        coerce: *const Coercion.Fn,
        type: *const Type,
        kind: Kind,

        /// Gets the value to convert: for `to`, the opaque value.
        pub const Fn = fn (ctx: *Context, from: Value) Error!Value;
        pub const Kind = enum { from, to };

        pub fn from(t: *const Type, func: *const Coercion.Fn) Coercion {
            return .{ .kind = .from, .type = t, .coerce = func };
        }

        pub fn to(t: *const Type, func: *const Coercion.Fn) Coercion {
            return .{ .kind = .to, .type = t, .coerce = func };
        }
    };

    pub const Info = struct {
        /// Called with the receiver as the first argument: `p.join("x")`.
        methods: []const Type.Member = &.{},
        coercions: []const Coercion = &.{},
        /// How the value looks as plain data: for field access, output,
        /// `==` and sorting. Without it, the value can't be used as data.
        /// `coercions` needs a `.to(value_type, ...)` that makes it.
        value_type: ?*const Type = null,

        pub fn findMethod(self: *const Info, name: []const u8) ?*const Type.Member {
            for (self.methods) |*m| if (std.mem.eql(u8, m.name, name)) return m;
            return null;
        }

        /// The coercion of `kind` for `t`. Plain types (string, bool,
        /// numbers) match by kind, others by pointer.
        pub fn findCoercion(self: *const Info, kind: Coercion.Kind, t: *const Type) ?*const Coercion.Fn {
            for (self.coercions) |c| if (c.kind == kind and c.type.sameAs(t)) return c.coerce;
            return null;
        }
    };

    pub fn typePtr(o: *const Opaque) *const Type {
        return o.type;
    }

    pub fn info(o: *const Opaque) *const Info {
        return &o.type.kind.@"opaque";
    }

    /// The value view, or null if the type has none.
    pub fn view(o: *const Opaque, ctx: *Context) Error!?Value {
        const value_t = o.info().value_type orelse return null;
        const get = o.info().findCoercion(.to, value_t) orelse return null;
        return try get(ctx, .{ .@"opaque" = o });
    }
};

/// A function implemented in Zig.
pub const Function = struct {
    call: *const fn (ctx: *Context, args: []const Value) Error!Value,
    /// Passed back to `call` as `ctx.userdata`, for functions that need state.
    userdata: ?*anyopaque = null,
    /// The parameter types, if declared (library files). Shown by the
    /// language server.
    params: ?[]const *const Type = null,
    /// The type of any further arguments after `params` (variadic), if
    /// declared: `run(T...)`.
    rest: ?*const Type = null,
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
    /// Where the innermost failing init call is written, if known:
    /// `.file()` inside `.run(...)`.
    at: ?Value.SourceToken = null,
    /// The evaluator making the call (opaque); lambdas use it to tell
    /// whether their errors were already reported.
    evaluator: ?*anyopaque = null,
    /// The error was already reported (e.g. inside a lambda body); the
    /// caller shouldn't add another message.
    reported: bool = false,
    /// Set when a function returns a value that isn't completely known
    /// (`sdn.passes` re-evaluates what was computed from such values).
    unknown_seen: ?*bool = null,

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
        inner.at = null;
        const result = function.call(&inner, args);
        if (ctx.unknown_seen) |seen| if (!seen.*) if (result) |v| {
            if (!try ctx.isKnown(v)) seen.* = true;
        } else |_| {};
        ctx.message = inner.message;
        if (inner.at) |at| ctx.at = at;
        ctx.reported = inner.reported;
        return result;
    }

    /// Whether `v` is completely known: no `.unknown` values in it and no
    /// pending opaque values (whose value view is `.unknown`).
    pub fn isKnown(ctx: *Context, v: Value) Allocator.Error!bool {
        switch (v.resolved()) {
            .unknown => return false,
            .@"opaque" => |o| {
                var inner: Context = .{ .arena = ctx.arena, .evaluator = ctx.evaluator };
                const view = o.view(&inner) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CallFailed => return true,
                };
                return if (view) |plain| ctx.isKnown(plain) else true;
            },
            .list => |items| for (items) |item| if (!try ctx.isKnown(item)) return false,
            .object => |fields| for (fields) |f| if (!try ctx.isKnown(f.value)) return false,
            .@"union" => |u| return ctx.isKnown(u.val.*),
            else => {},
        }
        return true;
    }

    /// Copies `value` into the arena and wraps it in an opaque value of
    /// `T.sdn_type`. Return it as `.{ .@"opaque" = o }`.
    pub fn makeOpaque(ctx: *Context, T: type, value: T) Error!*Opaque {
        const data = try ctx.arena.create(T);
        data.* = value;
        return ctx.makeOpaqueFromPtr(T, data);
    }

    /// An opaque value of `T.sdn_type` whose userdata is `value`. `value`
    /// must live as long as the result (e.g. in `ctx.arena`).
    pub fn makeOpaqueFromPtr(ctx: *Context, T: type, value: *T) Error!*Opaque {
        if (!@hasDecl(T, "sdn_type")) @compileError(@typeName(T) ++ " needs `pub const sdn_type: *const sdn.Type`");
        const o = try ctx.arena.create(Opaque);
        o.* = .of(T.sdn_type, value);
        return o;
    }

    pub fn expectValue(ctx: *Context, T: type, val: Value) Error!T {
        if (T == i64) return ctx.expectInt(val);
        if (T == f64) return ctx.expectFloat(val);
        if (T == []const u8) return ctx.expectString(val);
        if (T == []const Value) return ctx.expectList(val);
        if (T == []const Value.Field) return ctx.expectObject(val);
        if (T == *const Type) return ctx.expectType(val);
        if (T == Value) return val;
        if (T == *const Unit) return ctx.expectUnit(val);
        if (T == *const Module) return ctx.expectModule(val);
        if (T == *const Function) return ctx.expectFunction(val);
        return switch (@typeInfo(T)) {
            .int => @compileError("Only i64 integers are supported"),
            .float => @compileError("Only f64 floats are  supported"),
            .bool => ctx.expectBool(val),
            // `??T` tells a missing field (the default, outer null) from
            // an explicit `null` (inner null): `min: ??i64 = null`.
            .optional => |info| if (@typeInfo(info.child) == .optional)
                if (@typeInfo(@typeInfo(info.child).optional.child) == .optional)
                    @compileError("Triple optionals (???) are not allowed")
                else
                    try expectValue(ctx, info.child, val)
            else switch (val.resolved()) {
                .null => null,
                else => try expectValue(ctx, info.child, val),
            },
            .pointer => |info| switch (info.size) {
                .one => @compileError("Pointer Not supported"),
                // A list of other values: `[]const *const Type`.
                .slice => blk: {
                    const items = try ctx.expectList(val);
                    const out = try ctx.arena.alloc(info.child, items.len);
                    for (items, out) |item, *o| o.* = try expectValue(ctx, info.child, item);
                    break :blk out;
                },
                else => @compileError("Type" ++ @typeName(T) ++ " is not supported"),
            },
            .@"struct" => |info| if (info.is_tuple)
                ctx.expectTuple(T, try ctx.expectList(val))
            else
                ctx.expectStruct(T, try ctx.expectObject(val)),
            .@"enum" => return try ctx.expectEnum(T, val),
            else => @compileError("Type " ++ @typeName(T) ++ " is not supported here"),
        };
    }

    pub fn expectArgs(ctx: *Context, T: type, args: []const Value) Error!T {
        const count = @typeInfo(T).@"struct".field_names.len;
        try ctx.expectArgsCount(args, count);
        return ctx.expectTuple(T, args);
    }

    /// Converts `val` into the tagged union `T` like `sdn.eval` does: with
    /// `pub const sdn_explicit = false` the field is chosen by the value
    /// (`"x"` or a `Source`), else from `{ tag: payload }` or `.tag`.
    /// Fails the call with the conversion's message.
    pub fn expectUnion(ctx: *Context, T: type, val: Value) Error!T {
        if (@typeInfo(T) != .@"union") @compileError("expectUnion: " ++ @typeName(T) ++ " is not a union");
        const typed = @import("typed.zig");
        var diagnostics: typed.Diagnostics = .init(ctx.arena);
        return typed.fromValue(T, ctx.arena, val, &diagnostics) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidDocument => ctx.fail("{s}", .{if (diagnostics.messages.items.len != 0) diagnostics.messages.items[0].text else "invalid value"}),
        };
    }

    pub fn expectSingleArg(ctx: *Context, T: type, args: []const Value) Error!T {
        try ctx.expectArgsCount(args, 1);
        return ctx.expectValue(T, args[0]);
    }

    pub fn expectSingleArgValue(ctx: *Context, args: []const Value) Error!Value {
        try ctx.expectArgsCount(args, 1);
        return args[0];
    }

    pub fn expectArgsCount(ctx: *Context, args: []const Value, count: usize) Error!void {
        if (args.len != count) return ctx.fail("expected {d} argument(s), found {d}", .{ count, args.len });
    }

    pub fn expectStruct(ctx: *Context, T: type, fields: []const Value.Field) Error!T {
        const info = @typeInfo(T).@"struct";
        var res: T = undefined;
        var visited: [info.field_names.len]bool = @splat(false);
        for (fields) |field| {
            inline for (info.field_names, info.field_types, 0..) |name, FT, i| {
                if (std.mem.eql(u8, field.name, name)) {
                    if (visited[i]) return ctx.fail("field '{s}' is set more than once", .{field.name});
                    @field(res, name) = try ctx.expectValue(FT, field.value);
                    visited[i] = true;
                    break;
                }
            } else {
                return ctx.fail("unknown field '{s}', expected {s}", .{ field.name, comptime fieldList(info.field_names) });
            }
        }

        inline for (
            info.field_names,
            info.field_attrs,
            info.field_types,
            &visited,
        ) |name, attr, FT, v| {
            if (!v) {
                @field(res, name) = attr.defaultValue(FT) orelse
                    return ctx.fail("missing field '{s}'", .{name});
            }
        }
        return res;
    }

    /// "a, b or c"
    fn fieldList(comptime names: []const []const u8) []const u8 {
        comptime var text: []const u8 = "";
        inline for (names, 0..) |name, i| {
            text = text ++ (if (i == 0) "" else if (i == names.len - 1) " or " else ", ") ++ "'" ++ name ++ "'";
        }
        return if (names.len == 0) "no fields" else text;
    }

    pub fn expectTuple(ctx: *Context, T: type, values: []const Value) Error!T {
        const info = @typeInfo(T).@"struct";
        if (values.len != info.field_names.len)
            return ctx.fail("expected {d} values, found {d}", .{ info.field_names.len, values.len });
        var res: T = undefined;
        inline for (info.field_names, info.field_types, values) |name, FT, val|
            @field(res, name) = try ctx.expectValue(FT, val);
        return res;
    }

    pub fn expectList(ctx: *Context, value: Value) Error![]const Value {
        return switch (value.resolved()) {
            .list => |v| v,
            else => ctx.fail("expected list, found {s}", .{value.kindName()}),
        };
    }

    pub fn expectObject(ctx: *Context, value: Value) Error![]const Value.Field {
        return switch (value.resolved()) {
            .object => |v| v,
            else => ctx.fail("expected object, found {s}", .{value.kindName()}),
        };
    }

    pub fn expectEnum(ctx: *Context, E: type, value: Value) Error!E {
        return switch (value.resolved()) {
            .enum_literal => |lit| std.meta.stringToEnum(E, lit) orelse ctx.fail("invalid enum value '{s}'", .{lit}),
            else => ctx.fail("expected enum value, found {s}", .{value.kindName()}),
        };
    }

    pub fn expectOptional(ctx: *Context, value: Value) Error!?Value {
        _ = ctx;
        return switch (value.resolved()) {
            .null => null,
            else => value,
        };
    }

    pub fn expectBool(ctx: *Context, value: Value) Error!bool {
        return switch (value.resolved()) {
            .bool => |v| v,
            else => ctx.fail("expected an boolean, found {s}", .{value.kindName()}),
        };
    }

    pub fn expectInt(ctx: *Context, value: Value) Error!i64 {
        return switch (value.resolved()) {
            .int => |i| i,
            else => ctx.fail("expected an integer, found {s}", .{value.kindName()}),
        };
    }

    pub fn expectFloat(ctx: *Context, value: Value) Error!f64 {
        return switch (value.resolved()) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => ctx.fail("expected a number, found {s}", .{value.kindName()}),
        };
    }

    pub fn expectString(ctx: *Context, value: Value) Error![]const u8 {
        return switch (value.resolved()) {
            .string => |s| s,
            else => ctx.fail("expected a string, found {s}", .{value.kindName()}),
        };
    }

    pub fn expectType(ctx: *Context, value: Value) Error!*const Type {
        return switch (value.resolved()) {
            .type => |t| t,
            else => ctx.fail("expected a type, found {s}", .{value.kindName()}),
        };
    }
    pub fn expectUnit(ctx: *Context, value: Value) Error!*const Unit {
        return switch (value.resolved()) {
            .unit => |t| t,
            else => ctx.fail("expected a unit, found {s}", .{value.kindName()}),
        };
    }
    pub fn expectModule(ctx: *Context, value: Value) Error!*const Module {
        return switch (value) {
            .module => |t| t,
            else => ctx.fail("expected a module, found {s}", .{value.kindName()}),
        };
    }
    pub fn expectFunction(ctx: *Context, value: Value) Error!*const Function {
        return switch (value.resolved()) {
            .function => |t| t,
            else => ctx.fail("expected a function, found {s}", .{value.kindName()}),
        };
    }
};
