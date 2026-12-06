//! Library files: libraries written in SDN with the `lib` library.
//!
//!     //! Tools for greeting.
//!     use lib
//!     use types
//!
//!     /// Greets someone.
//!     greet: lib.function{ params: [types.string], returns: types.string, run: .shell("echo", "Hello,", .arg(0)) }
//!     /// Only implemented by the program that uses this library.
//!     hash: lib.function{ params: [types.string], returns: types.string }
//!     pi: 3.14159
//!     units{
//!       pt: lib.unit{ dimension: "length", factor: 0.000352778 },
//!     }
//!     os: lib.namespace{ value: "linux", members{ theme: "dark" } }
//!
//! Objects become namespaces (nested libraries), other values constants.
//! A function's doc is its `doc` option or else the field's `///` comment.
//!
//! `run` is how a declared function is executed: a function value (e.g. from
//! another library like `lua.execution{ ... }`) or `.shell(parts...)`, where
//! `.arg(n)` stands for the n-th argument. Without `run`, calls give a value
//! of the `returns` type that is only known when the program runs.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Sema = @import("Sema.zig");
const Eval = @import("Eval.zig");
const Library = @import("Library.zig");
const schema = @import("schema.zig");
const convert = @import("convert.zig");
const overrides = @import("overrides.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Type = value_types.Type;
const Unit = value_types.Unit;
const Function = value_types.Function;
const Context = value_types.Context;
const Error = value_types.Error;

/// The state of the `lib` library. Must outlive the library it creates.
pub const Lib = struct {
    /// Runs `.shell(...)` executions. Without it they fail.
    io: ?std.Io = null,

    pub fn library(self: *const Lib, gpa: Allocator) Allocator.Error!Library {
        var lib: Library = .{ .doc = "Declares the members of a library file." };
        errdefer lib.deinit(gpa);
        try lib.addFunction(gpa, "function", .{ .call = makeFunction, .userdata = @constCast(self), .params = &.{&function_options}, .returns = &any_type },
            \\`function{ params: [T, ...], returns: T, doc: "...", run: ... }` declares a function.
            \\`run` is a function or `.shell("cmd", .arg(0), ...)`; without it, results are only known when the program runs.
        );
        try lib.put(gpa, "unit", .{ .function = &unit_fn }, "`unit{ dimension: \"length\", factor: 0.001 }` declares a unit; `factor` is in base units.");
        try lib.put(gpa, "namespace", .{ .function = &namespace_fn }, "`namespace{ value: v, members{ ... } }`: a namespace that is also a value.");
        return lib;
    }
};

const unit_fn: Function = .{ .call = makeUnit, .params = &.{&unit_options}, .returns = &any_type };
const namespace_fn: Function = .{ .call = makeNamespace, .params = &.{&namespace_options}, .returns = &any_type };

// Signatures of the `lib` functions, for the language server.
const any_type: Type = .{ .kind = .any };
const optional_any: Type = .{ .kind = .{ .optional = &any_type } };
const string_type: Type = .{ .kind = .string };
const optional_string: Type = .{ .kind = .{ .optional = &string_type } };
const float_type: Type = .{ .kind = .float };
const optional_float: Type = .{ .kind = .{ .optional = &float_type } };
const list_of_types: Type = .{ .kind = .{ .list = schema.type_of_types } };
const optional_type: Type = .{ .kind = .{ .optional = schema.type_of_types } };
const optional_list: Type = .{ .kind = .{ .optional = &list_of_types } };
const optional_execution: Type = .{ .kind = .{ .optional = &schema.execution } };

const function_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "params", .type = &optional_list, .doc = "The parameter types, e.g. `[types.string, types.int]`. Default: none." },
    .{ .name = "returns", .type = &optional_type, .doc = "The result type. Default: any value. `types.nothing` makes it a function that can only be called in a `use` directive." },
    .{ .name = "doc", .type = &optional_string, .doc = "The documentation. Default: the field's `///` comments." },
    .{ .name = "run", .type = &optional_execution, .doc = "How the function runs: a function value or `.shell(\"cmd\", .arg(0), ...)`. Without it, results are only known when the program runs." },
} } };
const unit_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "dimension", .type = &string_type, .doc = "What the unit measures, e.g. `\"length\"`. Units of the same dimension convert into each other." },
    .{ .name = "factor", .type = &optional_float, .doc = "How many base units one of this unit is (for length: meters). Without it, the unit doesn't convert." },
    .{ .name = "name", .type = &optional_string, .doc = "The unit's name. Default: the field name." },
} } };
const namespace_options: Type = .{ .kind = .{ .@"struct" = &.{
    .{ .name = "value", .type = &optional_any, .doc = "The namespace's own value, used where the namespace is used as a value." },
    .{ .name = "members", .type = &optional_any, .doc = "The members, like the fields of a library file." },
} } };

fn objectArg(ctx: *Context, args: []const Value) Error![]const Value.Field {
    try ctx.expectArgs(args, 1);
    const v = args[0].resolved();
    if (v != .object) return ctx.fail("expected an object, found {s}", .{v.kindName()});
    return v.object;
}

fn typeOf(ctx: *Context, value: Value) Error!*const Type {
    const v = value.resolved();
    if (v != .type) return ctx.fail("expected a type, found {s}", .{v.kindName()});
    return v.type;
}

// ---------------------------------------------------------------------------
// Declared functions

const Declared = struct {
    params: []const *const Type,
    returns: *const Type,
    run: Run,
    io: ?std.Io,
};

const Run = union(enum) {
    none,
    function: *const Function,
    /// Command parts: strings, numbers or `.arg(n)` decl calls.
    shell: []const Value,
};

fn makeFunction(ctx: *Context, args: []const Value) Error!Value {
    const lib: *const Lib = @ptrCast(@alignCast(ctx.userdata.?));
    var params: []const *const Type = &.{};
    var returns: *const Type = schema.any_type;
    var doc: []const u8 = "";
    var run: Run = .none;
    for (try objectArg(ctx, args)) |f| {
        const v = f.value.resolved();
        if (std.mem.eql(u8, f.name, "params")) {
            if (v != .list) return ctx.fail("'params' must be a list of types, found {s}", .{v.kindName()});
            const list = try ctx.arena.alloc(*const Type, v.list.len);
            for (v.list, list) |item, *out| out.* = try typeOf(ctx, item);
            params = list;
        } else if (std.mem.eql(u8, f.name, "returns")) {
            returns = try typeOf(ctx, v);
        } else if (std.mem.eql(u8, f.name, "doc")) {
            doc = try ctx.string(v);
        } else if (std.mem.eql(u8, f.name, "run")) {
            run = switch (v) {
                .null => .none,
                .function => |function| .{ .function = function },
                .decl_call => |call| blk: {
                    if (!std.mem.eql(u8, call.name, "shell")) return ctx.fail("unknown execution '.{s}', expected '.shell(...)' or a function", .{call.name});
                    if (call.args.len == 0) return ctx.fail("'.shell()' needs a command", .{});
                    for (call.args) |part| switch (part) {
                        .string, .int, .float => {},
                        .decl_call => |arg| {
                            if (!std.mem.eql(u8, arg.name, "arg") or arg.args.len != 1 or arg.args[0] != .int) {
                                return ctx.fail("expected '.arg(n)', found '.{s}(...)'", .{arg.name});
                            }
                            const n = arg.args[0].int;
                            if (n < 0 or n >= params.len) return ctx.fail(".arg({d}) is out of range, the function has {d} parameter(s)", .{ n, params.len });
                        },
                        else => return ctx.fail("shell parts must be strings, numbers or .arg(n), found {s}", .{part.kindName()}),
                    };
                    break :blk .{ .shell = call.args };
                },
                else => return ctx.fail("'run' must be a function or '.shell(...)', found {s}", .{v.kindName()}),
            };
        } else return ctx.fail("unknown option '{s}', expected params, returns, doc or run", .{f.name});
    }

    // Try a lambda with values of the parameter types: finds type errors in
    // its body and checks what it gives against `returns`.
    if (run == .function and run.function.accepts_unknown) try probe(ctx, run.function, params, returns);

    const declared = try ctx.arena.create(Declared);
    declared.* = .{ .params = params, .returns = returns, .run = run, .io = lib.io };
    const function = try ctx.arena.create(Function);
    function.* = .{ .call = callDeclared, .userdata = declared, .params = params, .returns = returns, .doc = doc, .accepts_unknown = true };
    return .{ .function = function };
}

fn probe(ctx: *Context, function: *const Function, params: []const *const Type, returns: *const Type) Error!void {
    const args = try ctx.arena.alloc(Value, params.len);
    for (args, params) |*arg, param| arg.* = .{ .unknown = param };
    const result = (try ctx.callFunction(function, args)).resolved();
    if (returns.kind == .nothing) return;
    switch (result) {
        .unknown => |t| if (!schema.compatible(t, returns)) {
            return ctx.fail("'run' gives {s}, but 'returns' is {s}", .{ schema.describe(t), schema.describe(returns) });
        },
        else => _ = try checkValue(ctx, result, returns, "result of 'run'", 0),
    }
}

fn callDeclared(ctx: *Context, args: []const Value) Error!Value {
    const declared: *const Declared = @ptrCast(@alignCast(ctx.userdata.?));
    if (args.len != declared.params.len) return ctx.fail("expected {d} argument(s), found {d}", .{ declared.params.len, args.len });

    // Check the arguments; values only known later pass for now.
    const checked = try ctx.arena.alloc(Value, args.len);
    var any_unknown = false;
    for (args, declared.params, checked, 0..) |arg, param, *out, i| {
        if (arg.resolved() == .unknown) {
            any_unknown = true;
            out.* = arg;
            continue;
        }
        out.* = try checkValue(ctx, arg, param, "argument", i + 1);
    }
    if (any_unknown) return .{ .unknown = declared.returns };

    const result = switch (declared.run) {
        .none => return .{ .unknown = declared.returns },
        .function => |function| try ctx.callFunction(function, checked),
        .shell => |parts| try runShell(ctx, declared, parts, checked),
    };
    if (declared.returns.kind == .nothing) return .null;
    return checkValue(ctx, result, declared.returns, "result", 0);
}

fn checkValue(ctx: *Context, value: Value, t: *const Type, what: []const u8, index: usize) Error!Value {
    var issues: std.ArrayList(schema.Issue) = .empty;
    const checked = try schema.check(ctx.arena, value, t, &issues);
    if (issues.items.len == 0) return checked;
    var path: std.Io.Writer.Allocating = .init(ctx.arena);
    Ast.formatPath(issues.items[0].path, &path.writer) catch return error.OutOfMemory;
    const sep = if (path.written().len != 0) ": " else "";
    if (index != 0) return ctx.fail("{s} {d}: {s}{s}{s}", .{ what, index, path.written(), sep, issues.items[0].message });
    return ctx.fail("{s}: {s}{s}{s}", .{ what, path.written(), sep, issues.items[0].message });
}

fn runShell(ctx: *Context, declared: *const Declared, parts: []const Value, args: []const Value) Error!Value {
    const io = declared.io orelse return ctx.fail("'.shell' needs a program that can run commands", .{});
    var argv: std.ArrayList([]const u8) = .empty;
    for (parts) |part| {
        const v = switch (part) {
            .decl_call => |arg| args[@intCast(arg.args[0].int)],
            else => part,
        };
        try argv.append(ctx.arena, try argText(ctx, v));
    }
    const result = std.process.run(ctx.arena, io, .{ .argv = argv.items }) catch |err|
        return ctx.fail("cannot run '{s}': {t}", .{ argv.items[0], err });
    if (!result.term.success()) {
        return ctx.fail("'{s}' failed: {s}", .{ argv.items[0], std.mem.trim(u8, result.stderr, " \r\n") });
    }
    const output = std.mem.trimEnd(u8, result.stdout, "\r\n");
    // Strings are taken as they are; other results are read as SDN values.
    switch (declared.returns.kind) {
        .nothing => return .null,
        .string, .any => return .{ .string = output },
        else => return overrides.parseValue(ctx.arena, output) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidValue => ctx.fail("the output '{s}' is not {s}", .{ output, schema.describe(declared.returns) }),
        },
    }
}

/// An argument as command-line text; lists and objects as JSON.
fn argText(ctx: *Context, v: Value) Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .null => "null",
        .int, .float, .bool, .enum_literal, .quantity => try std.fmt.allocPrint(ctx.arena, "{f}", .{Eval.fmtScalar(v)}),
        .list, .object => blk: {
            var json: std.Io.Writer.Allocating = .init(ctx.arena);
            var report: convert.Report = .{ .arena = ctx.arena };
            convert.write(.json, v, &json.writer, &report) catch |err| switch (err) {
                error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported => return ctx.fail("cannot pass to a command: {s}", .{report.message}),
            };
            break :blk std.mem.trimEnd(u8, json.written(), "\n");
        },
        else => ctx.fail("{s} cannot be passed to a command", .{v.kindName()}),
    };
}

// ---------------------------------------------------------------------------
// Units and namespaces

fn makeUnit(ctx: *Context, args: []const Value) Error!Value {
    const unit = try ctx.arena.create(Unit);
    unit.* = .{ .name = "", .dimension = "" };
    for (try objectArg(ctx, args)) |f| {
        const v = f.value.resolved();
        if (std.mem.eql(u8, f.name, "dimension")) {
            unit.dimension = try ctx.string(v);
        } else if (std.mem.eql(u8, f.name, "factor")) {
            unit.factor = try ctx.float(v);
        } else if (std.mem.eql(u8, f.name, "name")) {
            unit.name = try ctx.string(v);
        } else return ctx.fail("unknown option '{s}', expected dimension, factor or name", .{f.name});
    }
    if (unit.dimension.len == 0) return ctx.fail("a unit needs a 'dimension'", .{});
    return .{ .unit = unit };
}

fn makeNamespace(ctx: *Context, args: []const Value) Error!Value {
    var own: ?Value = null;
    var members: []const Value.Field = &.{};
    for (try objectArg(ctx, args)) |f| {
        if (std.mem.eql(u8, f.name, "value")) {
            own = f.value;
        } else if (std.mem.eql(u8, f.name, "members")) {
            const v = f.value.resolved();
            if (v != .object) return ctx.fail("'members' must be an object, found {s}", .{v.kindName()});
            members = v.object;
        } else return ctx.fail("unknown option '{s}', expected value or members", .{f.name});
    }
    return .{ .library = try toLibrary(ctx.arena, members, own, "") };
}

/// Builds a library from the fields of an evaluated object. Everything is
/// allocated in `arena`.
pub fn toLibrary(arena: Allocator, fields: []const Value.Field, own: ?Value, doc: []const u8) Allocator.Error!*Library {
    const lib = try arena.create(Library);
    lib.* = .{ .value = own, .doc = doc };
    for (fields) |f| {
        const member: Value = switch (f.value) {
            .object => |nested| .{ .library = try toLibrary(arena, nested, null, f.doc) },
            .unit => |unit| blk: {
                // Units declared with `lib.unit` get the field's name.
                if (unit.name.len == 0) @constCast(unit).name = f.name;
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
fn annotate(tree: *const Ast, lib: *Library, items: []const Ast.Node.Index, path: []const u8) void {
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

        // Nested namespaces: a plain object, or `lib.namespace{ members{ ... } }`.
        if (member.value != .library) continue;
        const nested: *Library = @constCast(member.value.library);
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
        if (tags[value] == .object) annotate(tree, nested, tree.containerItems(value), path) else nested.source_path = path;
    }
}

/// Parses, resolves and evaluates a library file. On failure, `message`
/// says why, with `name:line:column`. The library lives in `arena`.
pub fn load(
    arena: Allocator,
    source: [:0]const u8,
    name: []const u8,
    libraries: []const Library.Named,
    message: *[]const u8,
) (Allocator.Error || error{InvalidLibrary})!*Library {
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
    annotate(tree, lib, tree.rootItems(), name);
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
    std_lib: Library,
    types_lib: Library,
    lib_state: Lib,
    lib_lib: Library,

    fn init(env: *TestEnv) !void {
        env.arena = .init(testing.allocator);
        env.std_lib = try stdlib.createStdLibrary(testing.allocator, .{});
        env.types_lib = try schema.createTypesLibrary(testing.allocator);
        env.lib_state = .{ .io = testing.io };
        env.lib_lib = try env.lib_state.library(testing.allocator);
    }

    fn deinit(env: *TestEnv) void {
        env.std_lib.deinit(testing.allocator);
        env.types_lib.deinit(testing.allocator);
        env.lib_lib.deinit(testing.allocator);
        env.arena.deinit();
    }

    fn libraries(env: *TestEnv, extra: []const Library.Named) ![]const Library.Named {
        var list: std.ArrayList(Library.Named) = .empty;
        try list.appendSlice(env.arena.allocator(), &.{
            .{ .name = "std", .library = &env.std_lib },
            .{ .name = "types", .library = &env.types_lib },
            .{ .name = "lib", .library = &env.lib_lib },
        });
        try list.appendSlice(env.arena.allocator(), extra);
        return list.items;
    }

    fn loadLibrary(env: *TestEnv, source: [:0]const u8) !*Library {
        var message: []const u8 = "";
        return load(env.arena.allocator(), source, "tools.sdn", try env.libraries(&.{}), &message) catch |err| {
            std.debug.print("{s}\n", .{message});
            return err;
        };
    }

    /// Evaluates a document that uses the library as `tools`.
    fn run(env: *TestEnv, tools: *Library, source: [:0]const u8) !Eval.Result {
        const a = env.arena.allocator();
        const libs = try env.libraries(&.{.{ .name = "tools", .library = tools }});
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
    \\greet: lib.function{ params: [types.string], returns: types.string, run: .shell("echo", "Hello,", .arg(0)) }
    \\add: lib.function{ params: [types.int, types.int], returns: types.int, run: .shell("expr", .arg(0), "+", .arg(1)) }
    \\/// Only the program implements this.
    \\hash: lib.function{ params: [types.string], returns: types.string }
    \\pi: 3.14159
    \\units{
    \\  pt: lib.unit{ dimension: "length", factor: 0.0254 / 72 },
    \\  cm: lib.unit{ dimension: "length", factor: 0.01 },
    \\}
    \\os: lib.namespace{ value: "linux", members{ theme: "dark" } }
;

test "load a library file" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const tools = try env.loadLibrary(tools_source);
    try testing.expectEqualStrings("Tools for tests.", tools.doc);
    try testing.expectEqualStrings("Greets someone.", tools.get("greet").?.doc);
    try testing.expectEqualStrings("Only the program implements this.", tools.get("hash").?.doc);
    try testing.expectEqualStrings("pt", tools.get("units").?.value.library.get("pt").?.value.unit.name);
    try testing.expectEqualStrings("linux", tools.get("os").?.value.library.value.?.string);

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
        \\setup: lib.function{ returns: types.nothing, run: .shell("true") }
    );
    const ok = try env.run(tools, "use tools.setup(), a: 1");
    try testing.expectEqual(@as(usize, 0), ok.errors.len);
    const bad = try env.run(tools, "use tools, a: tools.setup()");
    try testing.expectEqualStrings("'setup' returns nothing, it can only be used as `use tools.setup...`", bad.errors[0].message);
}

test "lambdas as run" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const tools = try env.loadLibrary(
        \\use lib, use types
        \\greet: lib.function{ params: [types.string], returns: types.string, run: [name] => "Hello, $name" }
        \\broken: lib.function{ params: [types.int], returns: types.int, run: [n] => 10 / n }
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
        .{ "run: [n] => n + \"x\"", "cannot apply '+' to an integer and a string" },
        .{ "run: [n] => n * 2", "'run' gives an integer, but 'returns' is a string" },
        .{ "run: [n] => n > 1", "'run' gives a bool, but 'returns' is a string" },
        .{ "run: [n] => !n", "'!' needs a bool, found an integer" },
        .{ "run: [a, b] => a", "the function expects 2 argument(s), found 1" },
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
    _ = try env.loadLibrary("use lib, use types\nf: lib.function{ params: [types.int], returns: types.string, run: [n] => \"$n\" }");
}

test "errors in library files" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena.allocator();
    const libs = try env.libraries(&.{});
    var message: []const u8 = "";
    try testing.expectError(error.InvalidLibrary, load(a, "use lib, use types, f: lib.function{ params: [types.int], run: .shell(\"x\", .arg(1)) }", "t.sdn", libs, &message));
    try testing.expectEqualStrings("t.sdn:1:24: .arg(1) is out of range, the function has 1 parameter(s)", message);
    try testing.expectError(error.InvalidLibrary, load(a, "use lib, f: lib.function{ run: 1 }", "t.sdn", libs, &message));
    try testing.expectEqualStrings("t.sdn:1:13: 'run' must be a function or '.shell(...)', found an integer", message);
}
