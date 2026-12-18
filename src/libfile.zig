//! Library files: libraries written in SDN with the `lib` library.
//!
//!     //! Tools for greeting.
//!     use lib
//!     use types
//!
//!     /// Greets someone.
//!     greet: lib.function{ params: [types.string], returns: types.string, is: [name] => "Hello, $name" }
//!     /// Only implemented by the program that uses this library.
//!     hash: lib.function{ params: [types.string], returns: types.string }
//!     pi: 3.14159
//!     units{
//!       pt: lib.unit{ dimension: "length", factor: 0.000352778 },
//!     }
//!     os: lib.module{ value: "linux", members{ theme: "dark" } }
//!
//! Objects become nested modules, other values constants.
//! A function's doc is its `doc` option or else the field's `///` comment.
//!
//! `is` is what a declared function does: a lambda (or another function
//! value). Without it, calls give a value of the `returns` type that is only
//! known when the program runs; the program implements the function. Running
//! commands or other OS access is up to the programs that use SDN.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Sema = @import("Sema.zig");
const Eval = @import("Eval.zig");
const Module = @import("Module.zig");
const schema = @import("schema.zig");
const convert = @import("convert.zig");
const overrides = @import("overrides.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Type = value_types.Type;
const Unit = value_types.Unit;
const Function = value_types.Function;
const Context = value_types.Context;
const Opaque = value_types.Opaque;
const Error = value_types.Error;

/// The `lib` library: `lib.function`, `lib.unit`, `lib.module`.
pub fn createLibLibrary(gpa: Allocator) Allocator.Error!Module {
    var lib: Module = .{ .doc = "Declares the members of a library file." };
    errdefer lib.deinit(gpa);
    try lib.put(gpa, "function", .{ .function = &function_fn },
        \\`function{ params: [T, ...], returns: T, doc: "...", is: [x, ...] => ... }` declares a function.
        \\`is` is a lambda; without it, results are only known when the program runs.
    );
    try lib.put(gpa, "unit", .{ .function = &unit_fn }, "`unit{ dimension: \"length\", factor: 0.001 }` declares a unit; `factor` is in base units.");
    try lib.put(gpa, "module", .{ .function = &module_fn }, "`module{ value: v, members{ ... } }`: a module that is also a value.");
    try lib.put(gpa, "opaque", .{ .function = &opaque_fn },
        \\`opaque{ decls{ ... }, methods{ ... }, value: T }` declares an opaque type that the
        \\program implements in Zig. Inits return the type, methods get the value first;
        \\`lib.self` stands for the type inside its own declaration, `name: lib.opaque_constant`
        \\in `decls{ ... }` declares a constant of the type.
    );
    try lib.put(gpa, "self", .{ .type = &self_type }, "The opaque type being declared, inside `lib.opaque{ ... }`.");
    try lib.put(gpa, "opaque_constant", .{ .type = &opaque_constant_type }, "In `lib.opaque{ decls{ name: lib.opaque_constant } }`: a constant of the type, made by the program (`.name`).");
    return lib;
}

const opaque_fn: Function = .{
    .call = makeOpaque,
    .params = &.{&opaque_options},
    .returns = &.type,
};

/// `lib.self`: replaced by the declared type in `lib.opaque{ ... }`.
pub const self_type: Type = .{ .kind = .any, .name = "Self" };

/// `lib.opaque_constant`: an init that is a constant of the declared type.
pub const opaque_constant_type: Type = .{ .kind = .any, .name = "OpaqueConstant" };

const function_fn: Function = .{
    .call = makeFunction,
    .params = &.{&function_options},
    .returns = &.any,
};

const unit_fn: Function = .{
    .call = makeUnit,
    .params = &.{&unit_options},
    .returns = &.any,
};
const module_fn: Function = .{
    .call = makeModule,
    .params = &.{&module_options},
    .returns = &.any,
};

// Signatures of the `lib` functions, for the language server.
const optional_any: Type = .optional(&.any);
const optional_string: Type = .optional(&.string);
const optional_float: Type = .optional(&.float);
const list_of_types: Type = .list(&.type);
const optional_type: Type = .optional(&.type);
const optional_list: Type = .optional(&list_of_types);
const any_function: Type = .function(.{});
const optional_function: Type = .optional(&any_function);

const function_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "params", .type = &optional_list, .doc = "The parameter types, e.g. `[types.string, types.int]`. Default: none." },
    .{ .name = "rest", .type = &optional_type, .doc = "The type of any number of further arguments after `params` (variadic), e.g. `rest: types.string` for `f(\"a\", \"b\")`. Default: none." },
    .{ .name = "returns", .type = &optional_type, .doc = "The result type. Default: any value. `types.nothing` makes it a function that can only be called in a `use` directive." },
    .{ .name = "doc", .type = &optional_string, .doc = "The documentation. Default: the field's `///` comments." },
    .{ .name = "is", .type = &optional_function, .doc = "What the function does: a lambda like `[x] => x * 2`, called with the checked arguments. Without it, results are only known when the program runs." },
} } };
const unit_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "dimension", .type = &.string, .doc = "What the unit measures, e.g. `\"length\"`. Units of the same dimension convert into each other." },
    .{ .name = "factor", .type = &optional_float, .doc = "How many base units one of this unit is (for length: meters). Without it, the unit doesn't convert." },
    .{ .name = "name", .type = &optional_string, .doc = "The unit's name. Default: the field name." },
} } };
const optional_object: Type = .optional(&.map(&any_function));
const opaque_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "decls", .type = &optional_object, .doc = "Ways to create a value: `{ file: lib.function{ params: [types.string] } }`. They return the type." },
    .{ .name = "methods", .type = &optional_object, .doc = "Methods: `{ join: lib.function{ params: [types.string], returns: lib.self } }`. The value is passed first." },
    .{ .name = "value", .type = &optional_type, .doc = "The type of the value view: what `x.field`, output and `==` use." },
    .{ .name = "from", .type = &optional_list, .doc = "Types the program converts into this type, e.g. `[types.string]`: a string can be given where the type is expected, and their inits can be used." },
    .{ .name = "to", .type = &optional_list, .doc = "Types the program converts this type into, e.g. `[types.string]` for `\"$x\"`." },
    .{ .name = "doc", .type = &optional_string, .doc = "The documentation. Default: the field's `///` comments." },
} } };

const module_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "value", .type = &optional_any, .doc = "The module's own value, used where the module is used as a value." },
    .{ .name = "members", .type = &optional_any, .doc = "The members, like the fields of a library file." },
} } };

// ---------------------------------------------------------------------------
// Declared functions

const Declared = struct {
    params: []const *const Type,
    /// Further arguments (variadic), if any.
    rest: ?*const Type = null,
    returns: *const Type,
    /// Null: implemented by the program.
    is: ?*const Function,
};

fn makeFunction(ctx: *Context, args: []const Value) Error!Value {
    const arg = try ctx.expectSingleArg(struct {
        params: ?[]const Value = null,
        rest: ?*const Type = null,
        returns: *const Type = &.any,
        doc: []const u8 = "",
        is: ?*const Function = null,
    }, args);
    var params: []const *const Type = &.{};
    if (arg.params) |arg_list| {
        const list = try ctx.arena.alloc(*const Type, arg_list.len);
        for (arg_list, list) |item, *out| out.* = try ctx.expectType(item);
        params = list;
    }
    // Try a lambda with values of the parameter types: finds type errors in
    // its body and checks what it gives against `returns`.
    if (arg.is) |is| if (is.accepts_unknown) try probe(ctx, is, params, arg.returns);

    const declared = try ctx.arena.create(Declared);
    declared.* = .{
        .params = params,
        .rest = arg.rest,
        .returns = arg.returns,
        .is = arg.is,
    };
    const function = try ctx.arena.create(Function);
    function.* = .{
        .call = callDeclared,
        .userdata = declared,
        .params = params,
        .rest = arg.rest,
        .returns = arg.returns,
        .doc = arg.doc,
        .accepts_unknown = true,
    };
    return .{ .function = function };
}

fn probe(ctx: *Context, function: *const Function, params: []const *const Type, returns: *const Type) Error!void {
    const args = try ctx.arena.alloc(Value, params.len);
    for (args, params) |*arg, param| arg.* = .{ .unknown = param };
    const result = (try ctx.callFunction(function, args)).resolved();
    if (returns.kind == .nothing) return;
    switch (result) {
        .unknown => |t| if (!schema.compatible(t, returns)) {
            return ctx.fail("'is' gives {s}, but 'returns' is {s}", .{ schema.describe(t), schema.describe(returns) });
        },
        else => _ = try checkValue(ctx, result, returns, "result of 'is'", 0),
    }
}

fn callDeclared(ctx: *Context, args: []const Value) Error!Value {
    const declared: *const Declared = @ptrCast(@alignCast(ctx.userdata.?));
    if (declared.rest == null and args.len != declared.params.len) return ctx.fail("expected {d} argument(s), found {d}", .{ declared.params.len, args.len });
    if (args.len < declared.params.len) return ctx.fail("expected at least {d} argument(s), found {d}", .{ declared.params.len, args.len });

    // Check the arguments; values only known later pass for now.
    const checked = try ctx.arena.alloc(Value, args.len);
    var any_unknown = false;
    for (args, checked, 0..) |arg, *out, i| {
        const param = if (i < declared.params.len) declared.params[i] else declared.rest.?;
        if (arg.resolved() == .unknown) {
            any_unknown = true;
            out.* = arg;
            continue;
        }
        out.* = try checkValue(ctx, arg, param, "argument", i + 1);
    }
    if (any_unknown) return .{ .unknown = declared.returns };

    const is = declared.is orelse return .{ .unknown = declared.returns };
    const result = try ctx.callFunction(is, checked);
    if (declared.returns.kind == .nothing) return .null;
    return checkValue(ctx, result, declared.returns, "result", 0);
}

fn checkValue(ctx: *Context, value: Value, t: *const Type, what: []const u8, index: usize) Error!Value {
    var issues: std.ArrayList(schema.Issue) = .empty;
    const checked = try schema.check(ctx.arena, value, t, &issues);
    if (issues.items.len == 0) return checked;
    // An init call inside the argument failed: the error is there.
    if (issues.items[0].at) |at| {
        ctx.at = at;
        return ctx.fail("{s}", .{issues.items[0].message});
    }
    var path: std.Io.Writer.Allocating = .init(ctx.arena);
    Ast.formatPath(issues.items[0].path, &path.writer) catch return error.OutOfMemory;
    const sep = if (path.written().len != 0) ": " else "";
    if (index != 0) return ctx.fail("{s} {d}: {s}{s}{s}", .{ what, index, path.written(), sep, issues.items[0].message });
    return ctx.fail("{s}: {s}{s}{s}", .{ what, path.written(), sep, issues.items[0].message });
}

// ---------------------------------------------------------------------------
// Units and modules

fn makeUnit(ctx: *Context, args: []const Value) Error!Value {
    const arg = try ctx.expectSingleArg(struct {
        dimension: []const u8,
        name: []const u8 = "",
        factor: ?f64 = null,
    }, args);
    const unit = try ctx.arena.create(Unit);
    unit.* = .{
        .name = arg.name,
        .dimension = arg.dimension,
        .factor = arg.factor,
    };
    if (unit.dimension.len == 0) return ctx.fail("a unit needs a 'dimension'", .{});
    return .{ .unit = unit };
}

fn makeOpaque(ctx: *Context, args: []const Value) Error!Value {
    const arg = try ctx.expectSingleArg(struct {
        decls: []const Value.Field = &.{},
        methods: []const Value.Field = &.{},
        value: ?*const Type = null,
        from: []const *const Type = &.{},
        to: []const *const Type = &.{},
        doc: []const u8 = "",
    }, args);
    // Created first, so `lib.self` can point to it.
    const t = try ctx.arena.create(Type);
    const decls = try ctx.arena.alloc(Type.Member, arg.decls.len);
    for (arg.decls, decls) |f, *out| {
        // `name: lib.opaque_constant`: a constant of the type, made by the program.
        const v = f.value.resolved();
        if (v == .type and v.type == &opaque_constant_type) {
            out.* = .{ .name = f.name, .value = .{ .unknown = t } };
            continue;
        }
        const declared = try declaredOf(ctx, f, "init");
        out.* = .{ .name = f.name, .doc = f.value.function.doc, .value = try declareFunction(ctx, declared.params, declared.rest, t, f.value.function.doc, t) };
    }
    const methods = try ctx.arena.alloc(Type.Member, arg.methods.len);
    for (arg.methods, methods) |f, *out| {
        const declared = try declaredOf(ctx, f, "method");
        // The value is the first argument.
        const params = try ctx.arena.alloc(*const Type, declared.params.len + 1);
        params[0] = t;
        @memcpy(params[1..], declared.params);
        out.* = .{ .name = f.name, .doc = f.value.function.doc, .value = try declareFunction(ctx, params, declared.rest, declared.returns, f.value.function.doc, t) };
    }
    // Declared only: converting gives a value known when the program runs.
    const coercions = try ctx.arena.alloc(Opaque.Coercion, arg.from.len + arg.to.len);
    for (arg.from, coercions[0..arg.from.len]) |from, *out| out.* = .from(selfOr(from, t), declaredCoercion);
    for (arg.to, coercions[arg.from.len..]) |to, *out| out.* = .to(selfOr(to, t), declaredCoercion);
    t.* = .@"opaque"("", arg.doc, decls, .{ .methods = methods, .value_type = arg.value, .coercions = coercions });
    return .{ .type = t };
}

fn selfOr(t: *const Type, self: *const Type) *const Type {
    return if (t == &self_type) self else t;
}

/// A coercion of a library file: only its types are known
/// (`schema.coerce` gives the result its type).
fn declaredCoercion(_: *Context, _: Value) Error!Value {
    return .{ .unknown = &.any };
}

/// The declaration of an init or method: a `lib.function` without `is`.
fn declaredOf(ctx: *Context, f: Value.Field, what: []const u8) Error!*const Declared {
    const v = f.value.resolved();
    if (v != .function or v.function.call != callDeclared) {
        const or_self = if (std.mem.eql(u8, what, "init")) " (or lib.opaque_constant)" else "";
        return ctx.fail("{s} '{s}' must be a lib.function{{ ... }}{s}, found {s}", .{ what, f.name, or_self, v.kindName() });
    }
    const declared: *const Declared = @ptrCast(@alignCast(v.function.userdata.?));
    if (declared.is != null) return ctx.fail("{s} '{s}': opaque types are implemented by the program, remove `is`", .{ what, f.name });
    return declared;
}

/// A function only the program implements, with `lib.self` replaced by `self`.
fn declareFunction(ctx: *Context, params: []const *const Type, rest: ?*const Type, returns: *const Type, doc: []const u8, self: *const Type) Error!Value {
    const replaced = try ctx.arena.alloc(*const Type, params.len);
    for (params, replaced) |p, *out| out.* = try replaceSelf(ctx.arena, p, self);
    const declared = try ctx.arena.create(Declared);
    declared.* = .{
        .params = replaced,
        .rest = if (rest) |r| try replaceSelf(ctx.arena, r, self) else null,
        .returns = try replaceSelf(ctx.arena, returns, self),
        .is = null,
    };
    const function = try ctx.arena.create(Function);
    function.* = .{ .call = callDeclared, .userdata = declared, .params = replaced, .rest = declared.rest, .returns = declared.returns, .doc = doc, .accepts_unknown = true };
    return .{ .function = function };
}

/// `t` with `lib.self` replaced by `self`, also inside lists and optionals.
fn replaceSelf(arena: Allocator, t: *const Type, self: *const Type) Allocator.Error!*const Type {
    // `self` may not be filled in yet.
    if (t == &self_type or t == self) return self;
    const inner = switch (t.kind) {
        .list, .optional, .map => |child| child,
        else => return t,
    };
    const replaced = try replaceSelf(arena, inner, self);
    if (replaced == inner) return t;
    const copy = try arena.create(Type);
    copy.* = t.*;
    switch (copy.kind) {
        .list, .optional, .map => |*child| child.* = replaced,
        else => unreachable,
    }
    return copy;
}

fn makeModule(ctx: *Context, args: []const Value) Error!Value {
    const arg = try ctx.expectSingleArg(struct {
        value: ?Value = null,
        members: []const Value.Field = &.{},
    }, args);
    return .{ .module = try toLibrary(ctx.arena, arg.members, arg.value, "") };
}

/// Builds a library from the fields of an evaluated object. Everything is
/// allocated in `arena`.
pub fn toLibrary(arena: Allocator, fields: []const Value.Field, own: ?Value, doc: []const u8) Allocator.Error!*Module {
    const lib = try arena.create(Module);
    lib.* = .{ .value = own, .doc = doc };
    for (fields) |f| {
        const member: Value = switch (f.value) {
            .object => |nested| .{ .module = try toLibrary(arena, nested, null, f.doc) },
            .unit => |unit| blk: {
                // Units declared with `lib.unit` get the field's name.
                if (unit.name.len == 0) @constCast(unit).name = f.name;
                break :blk f.value;
            },
            // Types declared with `lib.opaque` get the field's name and doc.
            .type => |t| blk: {
                if (t.kind == .@"opaque" and t.name.len == 0) {
                    @constCast(t).name = f.name;
                    if (t.doc.len == 0) @constCast(t).doc = f.doc;
                }
                break :blk f.value;
            },
            else => f.value,
        };
        const member_doc = if (f.value == .function and f.value.function.doc.len != 0) f.value.function.doc else f.doc;
        try lib.put(arena, f.name, member, member_doc);
    }
    return lib;
}

/// Records where each member is declared, for go to definition.
fn annotate(arena: Allocator, tree: *const Ast, sema: *const Sema, lib: *Module, items: []const Ast.Node.Index, path: []const u8) Allocator.Error!void {
    lib.source_path = path;
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    for (items) |item| {
        if (tags[item] != .field) continue;
        const token = main_tokens[item];
        const member = lib.members.getPtr(tree.identifierName(token)) orelse continue;
        const loc = tree.tokenLocation(token);
        const length: u32 = @intCast(tree.tokenSlice(token).len);
        member.location = .{ .line = loc.line, .column = loc.column, .end_column = loc.column + length };

        if (member.value == .type) try annotateType(arena, tree, sema, member.value.type, datas[item].lhs, path);
        // Nested modules: a plain object, or `lib.module{ members{ ... } }`.
        if (member.value != .module) continue;
        const nested: *Module = @constCast(member.value.module);
        var value = datas[item].lhs;
        if (tags[value] == .call_object) {
            const options = datas[value].rhs;
            value = for (tree.containerItems(options)) |option| {
                if (tags[option] == .field and std.mem.eql(u8, tree.identifierName(main_tokens[option]), "members")) break datas[option].lhs;
            } else {
                nested.source_path = path;
                continue;
            };
        }
        if (tags[value] == .object) try annotate(arena, tree, sema, nested, tree.containerItems(value), path) else nested.source_path = path;
    }
}

/// Records where the inits, methods and value fields of an opaque type
/// declared with `lib.opaque{ ... }` at `node` are declared.
fn annotateType(arena: Allocator, tree: *const Ast, sema: *const Sema, t: *const Type, node: Ast.Node.Index, path: []const u8) Allocator.Error!void {
    if (t.kind != .@"opaque") return;
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    if (tags[node] != .call_object) return;
    const info = &t.kind.@"opaque";
    for (tree.containerItems(datas[node].rhs)) |option| {
        if (tags[option] != .field) continue;
        const option_name = tree.identifierName(main_tokens[option]);
        const value = datas[option].lhs;
        if (std.mem.eql(u8, option_name, "value")) {
            const vt = info.value_type orelse continue;
            const fields = switch (vt.kind) {
                .@"struct" => |f| f,
                else => continue,
            };
            const object = schema.typeObjectNode(tree, sema, value, 0) orelse continue;
            try schema.annotateFields(arena, tree, sema, tree.containerItems(object), fields, path, 0);
            continue;
        }
        const members = if (std.mem.eql(u8, option_name, "decls")) t.decls else if (std.mem.eql(u8, option_name, "methods")) info.methods else continue;
        if (tags[value] != .object) continue;
        for (tree.containerItems(value)) |item| {
            if (tags[item] != .field) continue;
            const name = tree.identifierName(main_tokens[item]);
            for (members) |*m| if (std.mem.eql(u8, m.name, name)) {
                @constCast(m).source = try schema.sourceOf(arena, tree, main_tokens[item], path);
            };
        }
    }
}

/// Parses, resolves and evaluates a library file. On failure, `message`
/// says why, with `name:line:column`. The library lives in `arena`.
pub fn load(
    arena: Allocator,
    source: [:0]const u8,
    name: []const u8,
    libraries: []const Module.Named,
    message: *[]const u8,
) (Allocator.Error || error{InvalidLibrary})!*Module {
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
    const root = result.value.resolved();
    if (root != .object) {
        message.* = try std.fmt.allocPrint(arena, "{s}: a library file must be an object document", .{name});
        return error.InvalidLibrary;
    }

    // `//!` comments describe the library.
    var doc: std.ArrayList(u8) = .empty;
    var t: Ast.TokenIndex = 0;
    while (tree.tokenTag(t) == .container_doc_comment) : (t += 1) {
        if (doc.items.len != 0) try doc.append(arena, '\n');
        try doc.appendSlice(arena, std.mem.trim(u8, tree.tokenSlice(t)["//!".len..], " "));
    }
    const lib = try toLibrary(arena, root.object, null, doc.items);
    try annotate(arena, tree, sema, lib, tree.rootItems(), name);
    return lib;
}

fn fail(arena: Allocator, tree: *const Ast, name: []const u8, token: Ast.TokenIndex, text: []const u8, message: *[]const u8) (Allocator.Error || error{InvalidLibrary}) {
    const loc = tree.tokenLocation(token);
    message.* = try std.fmt.allocPrint(arena, "{s}:{d}:{d}: {s}", .{ name, loc.line + 1, loc.column + 1, text });
    return error.InvalidLibrary;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const stdlib = @import("stdlib.zig");

const TestEnv = struct {
    arena: std.heap.ArenaAllocator,
    std_lib: Module,
    types_lib: Module,
    lib_lib: Module,

    fn init(env: *TestEnv) !void {
        env.arena = .init(testing.allocator);
        env.std_lib = try stdlib.createStdLibrary(testing.allocator);
        env.types_lib = try schema.createTypesLibrary(testing.allocator);
        env.lib_lib = try createLibLibrary(testing.allocator);
    }

    fn deinit(env: *TestEnv) void {
        env.std_lib.deinit(testing.allocator);
        env.types_lib.deinit(testing.allocator);
        env.lib_lib.deinit(testing.allocator);
        env.arena.deinit();
    }

    fn libraries(env: *TestEnv, extra: []const Module.Named) ![]const Module.Named {
        var list: std.ArrayList(Module.Named) = .empty;
        try list.appendSlice(env.arena.allocator(), &.{
            .{ .name = "std", .module = &env.std_lib },
            .{ .name = "types", .module = &env.types_lib },
            .{ .name = "lib", .module = &env.lib_lib },
        });
        try list.appendSlice(env.arena.allocator(), extra);
        return list.items;
    }

    fn loadLibrary(env: *TestEnv, source: [:0]const u8) !*Module {
        var message: []const u8 = "";
        return load(env.arena.allocator(), source, "tools.sdn", try env.libraries(&.{}), &message) catch |err| {
            std.debug.print("{s}\n", .{message});
            return err;
        };
    }

    /// Evaluates a document that uses the library as `tools`.
    fn run(env: *TestEnv, tools: *Module, source: [:0]const u8) !Eval.Result {
        const a = env.arena.allocator();
        const libs = try env.libraries(&.{.{ .name = "tools", .module = tools }});
        const tree = try a.create(Ast);
        tree.* = try Ast.parse(a, source);
        const sema = try a.create(Sema);
        sema.* = try Sema.analyze(a, tree, .{ .libraries = libs });
        try testing.expectEqual(@as(usize, 0), sema.errors.len);
        return Eval.evaluate(a, tree, sema, .{ .libraries = libs });
    }
};

const tools_source =
    \\//! Tools for tests.
    \\use lib
    \\use types
    \\
    \\/// Greets someone.
    \\greet: lib.function{ params: [types.string], returns: types.string, is: [name] => "Hello, $name" }
    \\add: lib.function{ params: [types.int, types.int], returns: types.int, is: [a, b] => a + b }
    \\answer: lib.function{ returns: types.int, is: [] => 42 }
    \\/// Only the program implements this.
    \\hash: lib.function{ params: [types.string], returns: types.string }
    \\pi: 3.14159
    \\units{
    \\  pt: lib.unit{ dimension: "length", factor: 0.0254 / 72 },
    \\  cm: lib.unit{ dimension: "length", factor: 0.01 },
    \\}
    \\os: lib.module{ value: "linux", members{ theme: "dark" } }
;

test "load a library file" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const tools = try env.loadLibrary(tools_source);
    try testing.expectEqualStrings("Tools for tests.", tools.doc);
    try testing.expectEqualStrings("Greets someone.", tools.get("greet").?.doc);
    try testing.expectEqualStrings("Only the program implements this.", tools.get("hash").?.doc);
    try testing.expectEqualStrings("pt", tools.get("units").?.value.module.get("pt").?.value.unit.name);
    try testing.expectEqualStrings("linux", tools.get("os").?.value.module.value.?.string);

    const result = try env.run(tools,
        \\use tools
        \\use pt: tools.units.pt
        \\use cm: tools.units.cm
        \\a: tools.greet("SDN")
        \\b: tools.add(40, 2)
        \\c: tools.hash("x")
        \\d: "hash: $c"
        \\e: 1cm > 28pt
        \\f: "$tools.os/$tools.os.theme"
        \\g: tools.answer()
    );
    for (result.errors) |err| std.debug.print("{s}\n", .{err.message});
    try testing.expectEqual(@as(usize, 0), result.errors.len);
    const fields = result.value.object;
    try testing.expectEqualStrings("Hello, SDN", fields[0].value.string);
    try testing.expectEqual(@as(i64, 42), fields[1].value.int);
    // Without `run`, the value is only known when the program runs.
    try testing.expect(fields[2].value == .unknown);
    try testing.expect(fields[3].value == .unknown);
    try testing.expect(fields[4].value.bool);
    try testing.expectEqualStrings("linux/dark", fields[5].value.string);
    try testing.expectEqual(@as(i64, 42), fields[6].value.int);
}

test "arguments are checked" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const tools = try env.loadLibrary(tools_source);
    const result = try env.run(tools, "use tools\na: tools.greet(1)\nb: tools.add(1)");
    try testing.expectEqual(@as(usize, 2), result.errors.len);
    try testing.expectEqualStrings("argument 1: expected a string, found an integer", result.errors[0].message);
    try testing.expectEqualStrings("expected 2 argument(s), found 1", result.errors[1].message);
}

test "functions that return nothing" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const tools = try env.loadLibrary(
        \\use lib, use types
        \\setup: lib.function{ returns: types.nothing, is: [] => null }
    );
    const ok = try env.run(tools, "use tools.setup(), a: 1");
    try testing.expectEqual(@as(usize, 0), ok.errors.len);
    const bad = try env.run(tools, "use tools, a: tools.setup()");
    try testing.expectEqualStrings("'setup' returns nothing, it can only be used as `use tools.setup...`", bad.errors[0].message);
}

test "lambdas as is" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const tools = try env.loadLibrary(
        \\use lib, use types
        \\greet: lib.function{ params: [types.string], returns: types.string, is: [name] => "Hello, $name" }
        \\broken: lib.function{ params: [types.int], returns: types.int, is: [n] => 10 / n }
    );
    // Called from another document than the one that defines the lambda.
    const ok = try env.run(tools, "use tools, a: tools.greet(\"SDN\")");
    try testing.expectEqual(@as(usize, 0), ok.errors.len);
    try testing.expectEqualStrings("Hello, SDN", ok.value.object[0].value.string);
    const bad = try env.run(tools, "use tools, a: tools.broken(0)");
    try testing.expectEqualStrings("division by zero", bad.errors[0].message);
}

test "lambdas as run are checked against params and returns" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "is: [n] => n + \"x\"", "cannot apply '+' to an integer and a string" },
        .{ "is: [n] => n * 2", "'is' gives an integer, but 'returns' is a string" },
        .{ "is: [n] => n > 1", "'is' gives a bool, but 'returns' is a string" },
        .{ "is: [n] => !n", "'!' needs a bool, found an integer" },
        .{ "is: [a, b] => a", "the function expects 2 argument(s), found 1" },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrintSentinel(env.arena.allocator(), "use lib, use types\nf: lib.function{{ params: [types.int], returns: types.string, {s} }}", .{case[0]}, 0);
        var message: []const u8 = "";
        try testing.expectError(error.InvalidLibrary, load(env.arena.allocator(), source, "tools", try env.libraries(&.{}), &message));
        if (std.mem.indexOf(u8, message, case[1]) == null) {
            std.debug.print("expected '{s}' in '{s}'\n", .{ case[1], message });
            return error.TestUnexpectedResult;
        }
    }
    // Fine: a string, and `$n` makes one.
    _ = try env.loadLibrary("use lib, use types\nf: lib.function{ params: [types.int], returns: types.string, is: [n] => \"$n\" }");
}

test "opaque types that convert from and into other types" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const tools = try env.loadLibrary(
        \\use lib, use types
        \\Src: lib.opaque{ from: [types.string], to: [types.string] }
        \\open: lib.function{ params: [Src], returns: types.string }
        \\text: lib.function{ params: [types.string], returns: types.string }
        \\make: lib.function{ params: [], returns: Src }
    );
    const src_type = tools.get("Src").?.value.type;
    const coercions = src_type.kind.@"opaque".coercions;
    try testing.expectEqual(@as(usize, 2), coercions.len);
    try testing.expect(coercions[0].kind == .from and coercions[0].type.kind == .string);
    try testing.expect(coercions[1].kind == .to and coercions[1].type.kind == .string);

    // A string where a `Src` is expected, a `Src` where a string is.
    const result = try env.run(tools,
        \\use tools
        \\a: tools.open("x")
        \\b: tools.text(tools.make())
    );
    for (result.errors) |err| std.debug.print("{s}\n", .{err.message});
    try testing.expectEqual(@as(usize, 0), result.errors.len);
}

test "opaque types declared in a library file" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const tools = try env.loadLibrary(
        \\use lib, use types
        \\/// A file system path.
        \\Path: lib.opaque{
        \\  decls{ file: lib.function{ params: [types.string], doc: "A file." } },
        \\  methods{ join: lib.function{ params: [types.string], returns: lib.self } },
        \\  value: types.struct{ dir: types.string, name: types.string },
        \\}
        \\open: lib.function{ params: [Path], returns: types.string }
    );
    const path_type = tools.get("Path").?.value.type;
    try testing.expectEqualStrings("Path", path_type.name);
    try testing.expectEqualStrings("A file system path.", path_type.doc);
    const join = path_type.kind.@"opaque".findMethod("join").?.value.function;
    try testing.expect(join.params.?[0] == path_type and join.returns.? == path_type);

    // Only the program implements them: values are typed but unknown.
    const result = try env.run(tools,
        \\use tools
        \\use p: tools.Path.file("x/a")
        \\a: p.join("b")
        \\b: p.name
        \\c: "$p"
        \\d: tools.open(.file("y"))
    );
    for (result.errors) |err| std.debug.print("{s}\n", .{err.message});
    try testing.expectEqual(@as(usize, 0), result.errors.len);
    const fields = result.value.object;
    try testing.expect(fields[0].value.unknown == path_type);
    try testing.expect(fields[1].value.unknown.kind == .string);
    try testing.expect(fields[2].value.unknown.kind == .string);
    try testing.expect(fields[3].value.unknown.kind == .string);

    var message: []const u8 = "";
    const a = env.arena.allocator();
    try testing.expectError(error.InvalidLibrary, load(a, "use lib, use types\nP: lib.opaque{ methods{ m: lib.function{ is: [] => 1 } } }", "t.sdn", try env.libraries(&.{}), &message));
    try testing.expectEqualStrings("t.sdn:2:4: method 'm': opaque types are implemented by the program, remove `is`", message);
}

test "errors in library files" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena.allocator();
    const libs = try env.libraries(&.{});
    var message: []const u8 = "";
    try testing.expectError(error.InvalidLibrary, load(a, "use lib, f: lib.function{ is: 1 }", "t.sdn", libs, &message));
    try testing.expectEqualStrings("t.sdn:1:13: expected a function, found an integer", message);
    try testing.expectError(error.InvalidLibrary, load(a, "use lib, f: lib.function{ run: [] => 1 }", "t.sdn", libs, &message));
    try testing.expectEqualStrings("t.sdn:1:13: unknown field 'run', expected 'params', 'rest', 'returns', 'doc' or 'is'", message);
}

test "rest arguments" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const tools = try env.loadLibrary(
        \\use lib, use types
        \\join: lib.function{ rest: types.string, returns: types.string, is: parts => parts.join("-") }
        \\cat: lib.function{ params: [types.string], rest: types.union{ explicit: false, s: types.string, n: types.int }, returns: types.string }
    );
    const ok = try env.run(tools, "use tools\na: tools.join(\"x\", \"y\", \"z\")\nb: tools.join()\nc: tools.cat(\"a\", 1, \"b\")");
    for (ok.errors) |err| std.debug.print("{s}\n", .{err.message});
    try testing.expectEqual(@as(usize, 0), ok.errors.len);
    try testing.expectEqualStrings("x-y-z", ok.value.object[0].value.string);
    try testing.expectEqualStrings("", ok.value.object[1].value.string);
    try testing.expect(ok.value.object[2].value == .unknown);

    const bad = try env.run(tools, "use tools\na: tools.join(1)\nb: tools.cat()\nc: tools.cat(\"a\", true)");
    try testing.expectEqual(@as(usize, 3), bad.errors.len);
    try testing.expectEqualStrings("argument 1: expected a string, found an integer", bad.errors[0].message);
    try testing.expectEqualStrings("expected at least 1 argument(s), found 0", bad.errors[1].message);
    try testing.expectEqualStrings("argument 2: expected a string or an integer, found a bool", bad.errors[2].message);

    // Round trip through a generated library file.
    const a = env.arena.allocator();
    const generated = try @import("libgen.zig").generate(a, "tools", tools);
    try testing.expect(std.mem.indexOf(u8, generated.text, "join: lib.function{ params: [], rest: types.string, returns: types.string }") != null);
    try testing.expect(std.mem.indexOf(u8, generated.text, "explicit: false,") != null);
    const again = try env.loadLibrary(try a.dupeSentinel(u8, generated.text, 0));
    const cat = again.get("cat").?.value.function;
    try testing.expect(cat.rest.?.isImplicitUnion());
    try testing.expectEqual(@as(usize, 1), cat.params.?.len);
}
