//! Reading SDN into Zig types: `sdn.eval(Config, gpa, source, .{})`.
//!
//! The document is parsed, resolved and evaluated, and the result is
//! converted into `T`:
//!
//! - bool, integers (range-checked), floats (integers convert to floats)
//! - optionals (`null`), enums (`.name` or "name")
//! - structs from objects (missing fields use their default; unknown fields
//!   are an error unless `ignore_unknown_fields`), tuples from lists
//! - tagged unions from `{ tag: payload }` or `.tag` for void payloads
//! - slices and arrays from lists, `[]const u8` (and `[:0]const u8`, `[N]u8`) from strings
//! - `sdn.Value` keeps the evaluated value, `sdn.Value.Quantity` a quantity
//!
//! Decl literals work like in Zig. `.name` converts to the declaration
//! `T.name` if it has type `T`. `.name(args)` and `.name{ ... }` call
//! `T.name`, which must return `T` or `!T`; an `std.mem.Allocator` parameter
//! gets the result's arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Sema = @import("Sema.zig");
const Eval = @import("Eval.zig");
const Library = @import("Library.zig");
const stdlib = @import("stdlib.zig");
const Value = @import("Value.zig").Value;

pub const Options = struct {
    /// Provide the default `std` library. A library named "std" in
    /// `libraries` takes precedence.
    add_std: bool = true,
    std_config: stdlib.Config = .{},
    libraries: []const Library.Named = &.{},
    /// Fields that `T` doesn't have are ignored instead of an error.
    ignore_unknown_fields: bool = false,
    /// Receives the error messages when `eval` fails.
    diagnostics: ?*Diagnostics = null,
};

pub const Error = Allocator.Error || error{InvalidDocument};

/// The result of `eval`. All memory belongs to `arena`.
pub fn Parsed(comptime T: type) type {
    return struct {
        arena: *std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: @This()) void {
            const gpa = self.arena.child_allocator;
            self.arena.deinit();
            gpa.destroy(self.arena);
        }
    };
}

/// Error messages of a failed `eval`.
pub const Diagnostics = struct {
    arena: std.heap.ArenaAllocator,
    messages: std.ArrayList(Message) = .empty,

    pub const Message = struct {
        /// 1-based; 0 if the position is unknown.
        line: u32,
        column: u32,
        text: []const u8,
    };

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(d: *Diagnostics) void {
        d.arena.deinit();
    }

    fn add(d: *Diagnostics, tree: ?*const Ast, token: ?Ast.TokenIndex, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        var line: u32 = 0;
        var column: u32 = 0;
        if (tree != null and token != null) {
            const loc = tree.?.tokenLocation(token.?);
            line = loc.line + 1;
            column = loc.column + 1;
        }
        const text = try std.fmt.allocPrint(d.arena.allocator(), fmt, args);
        try d.messages.append(d.arena.allocator(), .{ .line = line, .column = column, .text = text });
    }

    /// One message per line, `line:column: text`.
    pub fn format(d: Diagnostics, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (d.messages.items) |m| {
            if (m.line != 0) try w.print("{d}:{d}: ", .{ m.line, m.column });
            try w.print("{s}\n", .{m.text});
        }
    }
};

/// Evaluates an SDN document and converts it into `T`.
pub fn eval(comptime T: type, gpa: Allocator, source: [:0]const u8, options: Options) Error!Parsed(T) {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(gpa);
    errdefer {
        arena.deinit();
        gpa.destroy(arena);
    }
    // The tree and the evaluated values are only needed until the
    // conversion is done.
    var work: std.heap.ArenaAllocator = .init(gpa);
    defer work.deinit();
    const w = work.allocator();
    const diag = options.diagnostics;

    const tree = try w.create(Ast);
    tree.* = try Ast.parse(w, source);
    if (tree.errors.len != 0) {
        if (diag) |d| for (tree.errors) |err| {
            var buf: std.Io.Writer.Allocating = .init(w);
            tree.renderError(err, &buf.writer) catch return error.OutOfMemory;
            try d.add(tree, err.token, "{s}", .{buf.written()});
        };
        return error.InvalidDocument;
    }

    // `std` lives in the result arena, because `sdn.Value` fields may point
    // into it.
    var libraries: std.ArrayList(Library.Named) = .empty;
    try libraries.appendSlice(w, options.libraries);
    if (options.add_std) {
        const std_lib = try arena.allocator().create(Library);
        std_lib.* = try stdlib.createStdLibrary(arena.allocator(), options.std_config);
        try libraries.append(w, .{ .name = "std", .library = std_lib });
    }

    const sema = try w.create(Sema);
    sema.* = try Sema.analyze(w, tree, .{ .libraries = libraries.items });
    if (sema.errors.len != 0) {
        if (diag) |d| for (sema.errors) |err| {
            var buf: std.Io.Writer.Allocating = .init(w);
            sema.renderError(err, &buf.writer) catch return error.OutOfMemory;
            try d.add(tree, err.token, "{s}", .{buf.written()});
        };
        return error.InvalidDocument;
    }

    const result = try Eval.evaluate(w, tree, sema, .{ .libraries = libraries.items });
    if (result.errors.len != 0) {
        if (diag) |d| for (result.errors) |err| try d.add(tree, err.token, "{s}", .{err.message});
        return error.InvalidDocument;
    }

    var c: Converter = .{
        .arena = arena.allocator(),
        .work = w,
        .tree = tree,
        .diagnostics = diag,
        .ignore_unknown_fields = options.ignore_unknown_fields,
    };
    const value = try c.convert(T, result.value);
    return .{ .arena = arena, .value = value };
}

/// Converts an evaluated value into `T` without a document, e.g. for values
/// from libraries. Memory is allocated in `arena`.
pub fn fromValue(comptime T: type, arena: Allocator, value: Value, diagnostics: ?*Diagnostics) Error!T {
    var c: Converter = .{ .arena = arena, .work = arena, .tree = null, .diagnostics = diagnostics, .ignore_unknown_fields = false };
    return c.convert(T, value);
}

const Converter = struct {
    arena: Allocator,
    work: Allocator,
    /// For locating fields in error messages.
    tree: ?*const Ast,
    diagnostics: ?*Diagnostics,
    ignore_unknown_fields: bool,
    path: std.ArrayList(Segment) = .empty,

    const Segment = union(enum) {
        field: []const u8,
        index: usize,
    };

    const ConvertError = Error;

    fn fail(c: *Converter, comptime fmt: []const u8, args: anytype) ConvertError {
        if (c.diagnostics) |d| {
            var path: std.ArrayList(u8) = .empty;
            for (c.path.items) |segment| switch (segment) {
                .field => |name| {
                    if (path.items.len != 0) try path.append(c.work, '.');
                    try path.appendSlice(c.work, name);
                },
                .index => |i| try path.print(c.work, "[{d}]", .{i}),
            };
            const message = try std.fmt.allocPrint(c.work, fmt, args);
            if (path.items.len == 0) {
                try d.add(c.tree, c.locate(), "{s}", .{message});
            } else {
                try d.add(c.tree, c.locate(), "{s}: {s}", .{ path.items, message });
            }
        }
        return error.InvalidDocument;
    }

    /// The name token of the innermost field on the current path that is
    /// written literally in the document.
    fn locate(c: *const Converter) ?Ast.TokenIndex {
        const tree = c.tree orelse return null;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        var found: ?Ast.TokenIndex = null;
        var node: Ast.Node.Index = if (tags[0] == .root_list) datas[0].lhs else 0;
        for (c.path.items) |segment| {
            if (node == 0 and tags[0] == .root_list) return found;
            switch (segment) {
                .field => |name| {
                    const items = switch (tags[node]) {
                        .root => tree.rootItems(),
                        .object => tree.containerItems(node),
                        else => return found,
                    };
                    for (items) |item| {
                        if (tags[item] == .field and std.mem.eql(u8, tree.identifierName(tree.nodes.items(.main_token)[item]), name)) {
                            found = tree.nodes.items(.main_token)[item];
                            node = datas[item].lhs;
                            break;
                        }
                    } else return found;
                },
                .index => |i| {
                    if (tags[node] != .list) return found;
                    const elements = tree.containerItems(node);
                    if (i >= elements.len) return found;
                    node = elements[i];
                    found = tree.firstToken(node);
                },
            }
        }
        return found;
    }

    fn convert(c: *Converter, comptime T: type, raw: Value) ConvertError!T {
        const value = raw.resolved();
        if (T == Value) return c.dupeValue(value);
        if (T == Value.Quantity) {
            if (value != .quantity) return c.mismatch("a quantity", value);
            return value.quantity;
        }

        switch (@typeInfo(T)) {
            .bool => {
                if (value != .bool) return c.mismatch("a bool", value);
                return value.bool;
            },
            .int => {
                if (value != .int) return c.mismatch("an integer", value);
                return std.math.cast(T, value.int) orelse
                    c.fail("{d} does not fit into {s}", .{ value.int, @typeName(T) });
            },
            .float => return switch (value) {
                .int => |i| @floatFromInt(i),
                .float => |f| @floatCast(f),
                else => c.mismatch("a number", value),
            },
            .optional => |o| {
                if (value == .null) return null;
                return try c.convert(o.child, value);
            },
            .@"enum" => |info| {
                const name = switch (value) {
                    .enum_literal, .string => |s| s,
                    .decl_call => |call| return try c.callDecl(T, info.decl_names, call.*),
                    else => return c.mismatch("an enum literal", value),
                };
                if (std.meta.stringToEnum(T, name)) |tag| return tag;
                if (try c.declValue(T, info.decl_names, name)) |decl| return decl;
                return c.fail("{s} has no value '{s}'", .{ @typeName(T), name });
            },
            .@"struct" => |info| return switch (value) {
                .object => |fields| if (info.is_tuple) c.mismatch("a list", value) else c.convertStruct(T, info, fields),
                .list => |items| if (info.is_tuple) c.convertTuple(T, info, items) else c.mismatch("an object", value),
                .enum_literal => |name| try c.declValue(T, info.decl_names, name) orelse
                    c.fail("{s} has no declaration '{s}' of its own type", .{ @typeName(T), name }),
                .decl_call => |call| c.callDecl(T, info.decl_names, call.*),
                else => c.mismatch(if (info.is_tuple) "a list" else "an object", value),
            },
            .@"union" => |info| {
                if (info.tag_type == null) @compileError("sdn.eval: untagged union " ++ @typeName(T) ++ " is not supported");
                return switch (value) {
                    .object => |fields| c.convertUnion(T, info, fields),
                    .enum_literal => |name| blk: {
                        inline for (info.field_names, info.field_types) |field_name, F| {
                            if (F == void and std.mem.eql(u8, field_name, name)) break :blk @unionInit(T, field_name, {});
                        }
                        break :blk try c.declValue(T, info.decl_names, name) orelse
                            c.fail("{s} has no field without payload named '{s}'", .{ @typeName(T), name });
                    },
                    .decl_call => |call| c.callDecl(T, info.decl_names, call.*),
                    else => c.mismatch("an object with one field", value),
                };
            },
            .pointer => |info| {
                if (info.size != .slice) @compileError("sdn.eval: only slices are supported, not " ++ @typeName(T));
                if (info.child == u8 and value == .string) {
                    if (comptime info.sentinel()) |s| return try c.arena.dupeSentinel(u8, value.string, s);
                    return try c.arena.dupe(u8, value.string);
                }
                if (value != .list) return c.mismatch(if (info.child == u8) "a string" else "a list", value);
                const items = if (comptime info.sentinel()) |s|
                    try c.arena.allocSentinel(info.child, value.list.len, s)
                else
                    try c.arena.alloc(info.child, value.list.len);
                for (value.list, items, 0..) |item, *out, i| {
                    try c.path.append(c.work, .{ .index = i });
                    out.* = try c.convert(info.child, item);
                    _ = c.path.pop();
                }
                return items;
            },
            .array => |info| {
                if (info.child == u8 and value == .string) {
                    if (value.string.len != info.len) return c.fail("expected a string of length {d}, found length {d}", .{ info.len, value.string.len });
                    return value.string[0..info.len].*;
                }
                if (value != .list) return c.mismatch("a list", value);
                if (value.list.len != info.len) return c.fail("expected {d} elements, found {d}", .{ info.len, value.list.len });
                var result: T = undefined;
                for (value.list, &result, 0..) |item, *out, i| {
                    try c.path.append(c.work, .{ .index = i });
                    out.* = try c.convert(info.child, item);
                    _ = c.path.pop();
                }
                return result;
            },
            else => @compileError("sdn.eval: unsupported type " ++ @typeName(T)),
        }
    }

    fn mismatch(c: *Converter, comptime expected: []const u8, found: Value) ConvertError {
        return c.fail("expected " ++ expected ++ ", found {s}", .{found.kindName()});
    }

    fn convertStruct(c: *Converter, comptime T: type, comptime info: std.lang.Type.Struct, fields: []const Value.Field) ConvertError!T {
        var result: T = undefined;
        var seen: [info.field_names.len]bool = @splat(false);

        for (fields) |f| {
            const index = inline for (info.field_names, 0..) |name, i| {
                if (std.mem.eql(u8, name, f.name)) break i;
            } else {
                if (c.ignore_unknown_fields) continue;
                return c.fail("{s} has no field '{s}'", .{ @typeName(T), f.name });
            };
            seen[index] = true;
            try c.path.append(c.work, .{ .field = f.name });
            inline for (info.field_names, info.field_types, 0..) |name, F, i| {
                if (i == index) @field(result, name) = try c.convert(F, f.value);
            }
            _ = c.path.pop();
        }

        inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, F, attrs, i| {
            if (!seen[i]) {
                if (comptime attrs.defaultValue(F)) |default| {
                    @field(result, name) = default;
                } else if (@typeInfo(F) == .optional) {
                    // Like a missing value in JSON: an optional without a default is null.
                    @field(result, name) = null;
                } else {
                    return c.fail("missing field '{s}'", .{name});
                }
            }
        }
        return result;
    }

    fn convertTuple(c: *Converter, comptime T: type, comptime info: std.lang.Type.Struct, items: []const Value) ConvertError!T {
        if (items.len != info.field_names.len) return c.fail("expected {d} elements, found {d}", .{ info.field_names.len, items.len });
        var result: T = undefined;
        inline for (info.field_names, info.field_types, 0..) |name, F, i| {
            try c.path.append(c.work, .{ .index = i });
            @field(result, name) = try c.convert(F, items[i]);
            _ = c.path.pop();
        }
        return result;
    }

    fn convertUnion(c: *Converter, comptime T: type, comptime info: std.lang.Type.Union, fields: []const Value.Field) ConvertError!T {
        if (fields.len != 1) return c.fail("expected an object with exactly one field for {s}, found {d} fields", .{ @typeName(T), fields.len });
        const f = fields[0];
        inline for (info.field_names, info.field_types) |name, F| {
            if (std.mem.eql(u8, name, f.name)) {
                try c.path.append(c.work, .{ .field = f.name });
                defer _ = c.path.pop();
                if (F == void) {
                    if (f.value != .null and !(f.value == .object and f.value.object.len == 0)) {
                        return c.fail("'{s}' has no payload, use .{s}", .{ name, name });
                    }
                    return @unionInit(T, name, {});
                }
                return @unionInit(T, name, try c.convert(F, f.value));
            }
        }
        return c.fail("{s} has no field '{s}'", .{ @typeName(T), f.name });
    }

    /// The declaration `T.name` if it is a constant of type `T`.
    fn declValue(c: *Converter, comptime T: type, comptime decl_names: []const [:0]const u8, name: []const u8) ConvertError!?T {
        _ = c;
        inline for (decl_names) |decl| {
            if (@TypeOf(@field(T, decl)) == T and std.mem.eql(u8, decl, name)) return @field(T, decl);
        }
        return null;
    }

    /// Calls `T.name(args)` for a decl literal call.
    fn callDecl(c: *Converter, comptime T: type, comptime decl_names: []const [:0]const u8, call: Value.DeclCall) ConvertError!T {
        inline for (decl_names) |decl| {
            const F = @TypeOf(@field(T, decl));
            if (comptime returnsSelf(T, F)) {
                if (std.mem.eql(u8, decl, call.name)) return c.callFunction(T, @field(T, decl), decl, call.args);
            }
        }
        return c.fail("{s} has no function '{s}' that returns it", .{ @typeName(T), call.name });
    }

    fn callFunction(c: *Converter, comptime T: type, comptime function: anytype, comptime name: []const u8, args: []const Value) ConvertError!T {
        const info = @typeInfo(@TypeOf(function)).@"fn";
        var params: std.meta.ArgsTuple(@TypeOf(function)) = undefined;
        comptime var value_params = 0;
        inline for (info.param_types) |P| {
            if (P.? != Allocator) value_params += 1;
        }
        if (args.len != value_params) return c.fail("'{s}' expects {d} argument(s), found {d}", .{ name, value_params, args.len });

        comptime var arg_index = 0;
        inline for (info.param_types, 0..) |P, i| {
            if (P.? == Allocator) {
                params[i] = c.arena;
            } else {
                try c.path.append(c.work, .{ .field = name });
                params[i] = try c.convert(P.?, args[arg_index]);
                _ = c.path.pop();
                arg_index += 1;
            }
        }
        const result = @call(.auto, function, params);
        if (@typeInfo(@TypeOf(result)) == .error_union) {
            return result catch |err| c.fail("'{s}' failed: {t}", .{ name, err });
        }
        return result;
    }

    /// Deep copy into the result arena, so `sdn.Value` fields outlive the
    /// document.
    fn dupeValue(c: *Converter, value: Value) ConvertError!Value {
        return switch (value) {
            .string => |s| .{ .string = try c.arena.dupe(u8, s) },
            .enum_literal => |s| .{ .enum_literal = try c.arena.dupe(u8, s) },
            .list => |items| blk: {
                const copy = try c.arena.alloc(Value, items.len);
                for (items, copy) |item, *out| out.* = try c.dupeValue(item);
                break :blk .{ .list = copy };
            },
            .object => |fields| blk: {
                const copy = try c.arena.alloc(Value.Field, fields.len);
                for (fields, copy) |f, *out| out.* = .{ .name = try c.arena.dupe(u8, f.name), .value = try c.dupeValue(f.value) };
                break :blk .{ .object = copy };
            },
            .decl_call => |call| blk: {
                const copy = try c.arena.create(Value.DeclCall);
                const args = try c.arena.alloc(Value, call.args.len);
                for (call.args, args) |arg, *out| out.* = try c.dupeValue(arg);
                copy.* = .{ .name = try c.arena.dupe(u8, call.name), .args = args };
                break :blk .{ .decl_call = copy };
            },
            else => value,
        };
    }
};

/// Whether `F` is a non-generic function returning `T` or `!T`.
fn returnsSelf(comptime T: type, comptime F: type) bool {
    const info = switch (@typeInfo(F)) {
        .@"fn" => |f| f,
        else => return false,
    };
    if (info.is_generic) return false;
    for (info.param_types) |P| if (P == null) return false;
    const R = info.return_type orelse return false;
    if (R == T) return true;
    return switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload == T,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const Config = struct {
    name: []const u8,
    port: u16 = 8080,
    ratio: f32,
    debug: bool = false,
    mode: Mode,
    tags: []const []const u8 = &.{},
    point: [2]i32,
    owner: ?[]const u8,
    window: Window = .default,
    backend: Backend,
    size: Value.Quantity,
    extra: Value = .null,

    const Mode = enum { fast, safe };

    const Window = struct {
        width: u32,
        height: u32,
        title: [:0]const u8 = "untitled",

        pub const default: Window = .{ .width = 800, .height = 600 };

        pub fn init(width: u32, height: u32) Window {
            return .{ .width = width, .height = height };
        }

        pub fn square(size: u32) !Window {
            if (size == 0) return error.ZeroSize;
            return .{ .width = size, .height = size };
        }

        pub fn titled(gpa: Allocator, opts: struct { title: []const u8 }) !Window {
            return .{ .width = 1, .height = 1, .title = try std.fmt.allocPrintSentinel(gpa, "[{s}]", .{opts.title}, 0) };
        }
    };

    const Backend = union(enum) {
        none,
        file: []const u8,
        server: struct { host: []const u8, port: u16 },
    };
};

fn expectEvalErrorContains(comptime T: type, source: [:0]const u8, expected: []const u8) !void {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidDocument, eval(T, testing.allocator, source, .{ .diagnostics = &diag }));
    if (std.mem.indexOf(u8, diag.messages.items[0].text, expected) == null) {
        std.debug.print("message: {s}\n", .{diag.messages.items[0].text});
        return error.TestUnexpectedMessage;
    }
}

fn expectEvalError(comptime T: type, source: [:0]const u8, expected: []const u8) !void {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidDocument, eval(T, testing.allocator, source, .{ .diagnostics = &diag }));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.print("{f}", .{diag});
    try testing.expectEqualStrings(expected, out.written());
}

test "eval into a struct" {
    const parsed = try eval(Config, testing.allocator,
        \\use std
        \\use pt: std.units.pt
        \\use app{ base: "demo" }
        \\name: "$app.base-server"
        \\ratio: 1
        \\mode: .safe
        \\tags: [ "a", "b" ]
        \\point: [ 1, -2 ]
        \\owner: null
        \\window: .init(1024, 768)
        \\backend{ server{ host: "localhost", port: 9000 } }
        \\size: 2 * 6pt
        \\extra{ anything: [1, "x"] }
    , .{});
    defer parsed.deinit();
    const c = parsed.value;
    try testing.expectEqualStrings("demo-server", c.name);
    try testing.expectEqual(@as(u16, 8080), c.port);
    try testing.expectEqual(@as(f32, 1), c.ratio);
    try testing.expectEqual(Config.Mode.safe, c.mode);
    try testing.expectEqual(@as(usize, 2), c.tags.len);
    try testing.expectEqual([2]i32{ 1, -2 }, c.point);
    try testing.expect(c.owner == null);
    try testing.expectEqual(@as(u32, 1024), c.window.width);
    try testing.expectEqualStrings("untitled", c.window.title);
    try testing.expectEqualStrings("localhost", c.backend.server.host);
    try testing.expectEqual(@as(i64, 12), c.size.number.int);
    try testing.expectEqualStrings("pt", c.size.unit.name);
    try testing.expectEqualStrings("x", c.extra.object[0].value.list[1].string);
}

test "decl literals" {
    const W = Config.Window;
    const check = struct {
        fn check(source: [:0]const u8, width: u32, title: []const u8) !void {
            const parsed = try eval(struct { w: W }, testing.allocator, source, .{});
            defer parsed.deinit();
            try testing.expectEqual(width, parsed.value.w.width);
            try testing.expectEqualStrings(title, parsed.value.w.title);
        }
    }.check;
    try check("w: .default", 800, "untitled");
    try check("w: .init(3, 4)", 3, "untitled");
    try check("w: .square(5)", 5, "untitled");
    // An Allocator parameter gets the result's arena; `.f{ ... }` passes an object.
    try check("w: .titled{ title: \"hi\" }", 1, "[hi]");
    // Plain objects still work.
    try check("w{ width: 7, height: 8 }", 7, "untitled");

    try expectEvalError(struct { w: W }, "w: .square(0)", "1:1: w: 'square' failed: ZeroSize\n");
    try expectEvalErrorContains(struct { w: W }, "w: .nope", "has no declaration 'nope' of its own type");
    try expectEvalError(struct { w: W }, "w: .init(1)", "1:1: w: 'init' expects 2 argument(s), found 1\n");
}

test "unions" {
    const B = Config.Backend;
    const check = struct {
        fn check(source: [:0]const u8, expected: std.meta.Tag(B)) !void {
            const parsed = try eval(struct { b: B }, testing.allocator, source, .{});
            defer parsed.deinit();
            try testing.expectEqual(expected, std.meta.activeTag(parsed.value.b));
        }
    }.check;
    try check("b: .none", .none);
    try check("b{ file: \"x.log\" }", .file);
    try check("b{ none{} }", .none);
    try expectEvalErrorContains(struct { b: B }, "b{ file: \"a\", none: null }", "b: expected an object with exactly one field");
}

test "error messages point at the field" {
    const S = struct { a: struct { b: u8 }, list: []const u8 = "" };
    try expectEvalError(S, "a{\n  b: 300\n}", "2:3: a.b: 300 does not fit into u8\n");
    try expectEvalError(S, "a{ b: \"x\" }", "1:4: a.b: expected an integer, found a string\n");
    try expectEvalError(S, "a{}", "1:1: a: missing field 'b'\n");
    try expectEvalErrorContains(S, "a{ b: 1, c: 2 }", "has no field 'c'");
    // Syntax, name and evaluation errors come with positions too.
    try expectEvalError(S, "a{ b: }", "1:7: expected expression, found '}'\n");
    try expectEvalError(S, "a{ b: c }", "1:7: unknown name 'c'\n");
    try expectEvalError(S, "a{ b: 1 / 0 }", "1:9: division by zero\n");
}

test "unknown fields" {
    const S = struct { a: u8 };
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidDocument, eval(S, testing.allocator, "a: 1, b: 2", .{ .diagnostics = &diag }));
    try testing.expect(std.mem.indexOf(u8, diag.messages.items[0].text, "has no field 'b'") != null);
    const parsed = try eval(S, testing.allocator, "a: 1, b: 2", .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqual(@as(u8, 1), parsed.value.a);
}

test "libraries" {
    var host: Library = .{};
    defer host.deinit(testing.allocator);
    try host.put(testing.allocator, "version", .{ .int = 3 }, "");

    const S = struct { v: u8, pi: f64 };
    const parsed = try eval(S, testing.allocator, "use host, use std, v: host.version, pi: std.math.pi", .{
        .libraries = &.{.{ .name = "host", .library = &host }},
    });
    defer parsed.deinit();
    try testing.expectEqual(@as(u8, 3), parsed.value.v);

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidDocument, eval(struct { v: u8 }, testing.allocator, "use std, v: 1", .{ .add_std = false, .diagnostics = &diag }));
    try testing.expectEqualStrings("unknown library 'std'", diag.messages.items[0].text);
}

test "list documents" {
    const parsed = try eval([]const struct { x: u8 }, testing.allocator, "[ { x: 1 }, { x: 2 } ]", .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(u8, 2), parsed.value[1].x);
}

test "types with private declarations" {
    const parsed = try eval(struct { p: @import("typed_test_types.zig").WithPrivate }, testing.allocator, "p: .make(2)", .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(u8, 4), parsed.value.p.x);
}
