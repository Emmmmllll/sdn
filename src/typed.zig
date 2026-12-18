//! Reading SDN into Zig types: `sdn.eval(Config, gpa, source, .{})`.
//!
//! The document is parsed, resolved and evaluated, and the result is
//! converted into `T`:
//!
//! - bool, integers (range-checked), floats (integers convert to floats)
//! - optionals (`null`), enums (`.name` or "name")
//! - structs from objects (missing fields use their default; unknown fields
//!   are an error unless `ignore_unknown_fields`), tuples from lists
//! - tagged unions from `{ tag: payload }` or `.tag` for void payloads; with
//!   `pub const sdn_explicit = false` from a value of one of the field types
//!   (`"x"`, `.file("x")`), the field chosen by the value
//! - slices and arrays from lists, `[]const u8` (and `[:0]const u8`, `[N]u8`) from strings
//! - `sdn.Value` keeps the evaluated value, `sdn.Value.Quantity` a quantity
//! - `typed.Map(V)` from objects with any field names (schema `map(V)`)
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
const analysis = @import("analysis.zig");
const Module = @import("Module.zig");
const stdlib = @import("stdlib.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;

pub const Options = struct {
    /// Provide the default `std` library. A library named "std" in
    /// `libraries` takes precedence.
    add_std: bool = true,
    libraries: []const Module.Named = &.{},
    /// Fields that `T` doesn't have are ignored instead of an error.
    ignore_unknown_fields: bool = false,
    /// Receives the error messages when `eval` fails.
    diagnostics: ?*Diagnostics = null,
    /// Reads library files named in the document's `std.library`. Without it,
    /// documents that name files fail.
    files: ?analysis.Files = null,
    /// The document's directory, for the paths in `std.schema` and `std.library`.
    base_dir: []const u8 = ".",
    /// Don't load the libraries the document configures.
    ignore_document_libraries: bool = false,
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

    pub fn add(d: *Diagnostics, tree: ?*const Ast, token: ?Ast.TokenIndex, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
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
    // Everything lives in the result's arena: `sdn.Value` fields may point
    // into libraries.
    const a = arena.allocator();
    const diag = options.diagnostics;

    var libraries: std.ArrayList(Module.Named) = .empty;
    try libraries.appendSlice(a, options.libraries);
    if (options.add_std) {
        const std_lib = try a.create(Module);
        std_lib.* = try stdlib.createStdLibrary(a);
        try libraries.append(a, .{ .name = "std", .module = std_lib });
    }

    // `T` is the schema, so the document's schema has no effect.
    const result = try analysis.analyze(a, source, .{
        .libraries = libraries.items,
        .ignore_document_schema = true,
        .expected = schemaOf(T),
        .ignore_document_libraries = options.ignore_document_libraries,
        .files = options.files,
        .base_dir = options.base_dir,
    });
    const tree = result.tree;
    if (diag) |d| try reportAnalysis(d, a, result);
    if (result.hasErrors()) return error.InvalidDocument;

    var c: Converter = .{
        .arena = a,
        .work = a,
        .tree = tree,
        .diagnostics = diag,
        .ignore_unknown_fields = options.ignore_unknown_fields,
    };
    const value = try c.convert(T, result.result.?.value);
    return .{ .arena = arena, .value = value };
}

/// Adds the problems of an analyzed document to `d`: syntax, names,
/// configuration, evaluation and schema problems.
pub fn reportAnalysis(d: *Diagnostics, arena: Allocator, result: analysis.Analysis) Allocator.Error!void {
    const tree = result.tree;
    for (tree.errors) |err| {
        var buf: std.Io.Writer.Allocating = .init(arena);
        tree.renderError(err, &buf.writer) catch return error.OutOfMemory;
        try d.add(tree, err.token, "{s}", .{buf.written()});
    }
    for (result.sema.errors) |err| {
        var buf: std.Io.Writer.Allocating = .init(arena);
        result.sema.renderError(err, &buf.writer) catch return error.OutOfMemory;
        try d.add(tree, err.token, "{s}", .{buf.written()});
    }
    for (result.config_errors) |err| try d.add(tree, err.token, "{s}", .{err.text});
    // Unresolved names fail again when evaluated; report them once.
    if (result.sema.errors.len == 0) if (result.result) |r| for (r.errors) |err| try d.add(tree, err.token, "{s}", .{err.message});
    for (result.schema_issues) |issue| {
        var path: std.Io.Writer.Allocating = .init(arena);
        Ast.formatPath(issue.path, &path.writer) catch return error.OutOfMemory;
        const sep = if (path.written().len != 0) ": " else "";
        try d.add(tree, Value.SourceToken.in(issue.at, tree) orelse tree.locatePath(issue.path), "{s}{s}{s}", .{ path.written(), sep, issue.message });
    }
}

/// Converts `value`, found at `path` in the document `tree`, into `T`.
/// Messages name the full path and point into the document.
pub fn convertAt(comptime T: type, arena: Allocator, tree: *const Ast, value: Value, path: []const Ast.PathSegment, diagnostics: ?*Diagnostics) Error!T {
    var c: Converter = .{ .arena = arena, .work = arena, .tree = tree, .diagnostics = diagnostics, .ignore_unknown_fields = false };
    try c.path.appendSlice(arena, path);
    return c.convert(T, value);
}

/// The schema type for reading documents into `T` with `sdn.eval`, e.g. for
/// a runner's description or the language server. Zig default values become
/// field defaults. A type can bring its own SDN type with
/// `pub const sdn_type: *const sdn.Type`, and field docs with
/// `pub const sdn_docs = .{ .field = "doc" }`.
pub fn schemaOf(comptime T: type) *const Type {
    return comptime typePtr(T, 0);
}

/// An object with any field names whose values are `V`, in document order.
/// Its schema is `map(V)`. E.g. `env: typed.Map([]const u8) = .empty`.
pub fn Map(comptime V: type) type {
    return struct {
        entries: []const Entry,

        pub const Entry = struct { key: []const u8, value: V };
        pub const empty: @This() = .{ .entries = &.{} };
        /// Marks the type for `schemaOf` and the converter.
        pub const sdn_map_value = V;

        pub fn get(m: @This(), key: []const u8) ?V {
            for (m.entries) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
            return null;
        }

        pub fn contains(m: @This(), key: []const u8) bool {
            return m.get(key) != null;
        }

        pub fn count(m: @This()) usize {
            return m.entries.len;
        }
    };
}

fn isMap(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "sdn_map_value") and T == Map(T.sdn_map_value);
}

/// The type of `T`: its own `sdn_type` (kept as the same pointer, so
/// opaque types are recognized), or one derived from it. Deeply nested
/// (e.g. recursive) types end in `any`.
fn typePtr(comptime T: type, comptime depth: usize) *const Type {
    if (hasSdnType(T)) return T.sdn_type;
    if (depth > 12) return &.any;
    return staticType(typeOf(T, depth + 1));
}

const Type = value_types.Type;

fn staticType(comptime t: Type) *const Type {
    return &struct {
        const value = t;
    }.value;
}

fn staticValue(comptime v: Value) *const Value {
    return &struct {
        const value = v;
    }.value;
}

fn typeOf(comptime T: type, comptime depth: usize) Type {
    if (T == Value) return .any;
    if (T == Value.Quantity) return .quantity(.{});
    if (comptime isMap(T)) return .map(typePtr(T.sdn_map_value, depth));
    return switch (@typeInfo(T)) {
        .bool => .bool,
        .int => .int(.{
            .min = if (std.math.minInt(T) > std.math.minInt(i64)) std.math.minInt(T) else null,
            .max = if (std.math.maxInt(T) < std.math.maxInt(i64)) std.math.maxInt(T) else null,
        }),
        .float => .float,
        .optional => |info| .optional(typePtr(info.child, depth)),
        .pointer => |info| if (info.size == .slice and info.child == u8) .string else if (info.size == .slice) .list(typePtr(info.child, depth)) else .any,
        .array => |info| if (info.child == u8) .string else .list(typePtr(info.child, depth)),
        .@"enum" => |info| .@"enum"(info.field_names),
        .@"struct" => |info| if (info.is_tuple) .list(&.any) else blk: {
            var fields: [info.field_names.len]Type.Field = undefined;
            for (info.field_names, info.field_types, info.field_attrs, &fields) |name, F, attrs, *out| {
                out.* = .{ .name = name, .type = typePtr(F, depth), .doc = docOf(T, name) };
                if (attrs.defaultValue(F)) |default| if (valueOf(F, default)) |v| {
                    out.default = staticValue(v);
                };
            }
            const final = fields;
            break :blk .@"struct"("", &final);
        },
        .@"union" => |info| blk: {
            var fields: [info.field_names.len]Type.Field = undefined;
            for (info.field_names, info.field_types, &fields) |name, F, *out| {
                out.* = .{ .name = name, .type = if (F == void) &.void else typePtr(F, depth), .doc = docOf(T, name) };
            }
            const final = fields;
            if (!isExplicit(T)) {
                if (@import("schema.zig").implicitConflict(&final)) |c| {
                    const a = final[c.first].name;
                    const b = final[c.second].name;
                    if (c.first == c.second) @compileError(@typeName(T) ++ ": field '" ++ a ++ "' can't be part of a union with `sdn_explicit = false` (void, optional or any)");
                    if (c.init.len != 0) @compileError(@typeName(T) ++ ": fields '" ++ a ++ "' and '" ++ b ++ "' both have '." ++ c.init ++ "' (`sdn_explicit = false`)");
                    @compileError(@typeName(T) ++ ": fields '" ++ a ++ "' and '" ++ b ++ "' take the same kind of value (`sdn_explicit = false`)");
                }
                break :blk .implicitUnion("", &final);
            }
            break :blk .@"union"("", &final);
        },
        else => .any,
    };
}

/// False for a union with `pub const sdn_explicit = false`: its field is
/// chosen by the value's type.
fn isExplicit(comptime T: type) bool {
    return !(@typeInfo(T) == .@"union" and @hasDecl(T, "sdn_explicit") and !T.sdn_explicit);
}

fn hasSdnType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "sdn_type"),
        else => false,
    };
}

fn hasFromSdnValue(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "fromSdnValue"),
        else => false,
    };
}

fn docOf(comptime T: type, comptime name: []const u8) []const u8 {
    if (!@hasDecl(T, "sdn_docs")) return "";
    return if (@hasField(@TypeOf(T.sdn_docs), name)) @field(T.sdn_docs, name) else "";
}

/// A Zig default value as an SDN value, or null if it has none (then the
/// field has no default in the schema).
fn valueOf(comptime F: type, comptime v: F) ?Value {
    if (F == Value) return v;
    if (F == Value.Quantity) return .{ .quantity = v };
    // An opaque type's value can't be made at compile time.
    if (comptime hasSdnType(F) and F.sdn_type.kind == .@"opaque") return null;
    if (comptime isMap(F)) {
        var fields: [v.entries.len]Value.Field = undefined;
        for (v.entries, &fields) |e, *out| {
            out.* = .{ .name = e.key, .value = valueOf(F.sdn_map_value, e.value) orelse return null };
        }
        const final = fields;
        return .{ .object = &final };
    }
    return switch (@typeInfo(F)) {
        .bool => .{ .bool = v },
        .int => if (v >= std.math.minInt(i64) and v <= std.math.maxInt(i64)) .{ .int = v } else null,
        .comptime_int => .{ .int = v },
        .float, .comptime_float => .{ .float = v },
        .@"enum" => .{ .enum_literal = @tagName(v) },
        .optional => |info| if (v) |inner| valueOf(info.child, inner) else .null,
        .pointer => |info| switch (info.size) {
            .slice => if (info.child == u8) .{ .string = v } else listOf(info.child, v),
            // E.g. `*const [3]u8`.
            .one => switch (@typeInfo(info.child)) {
                .array => valueOf(info.child, v.*),
                else => null,
            },
            else => null,
        },
        .array => |info| if (info.child == u8) .{ .string = staticArray(v) } else listOf(info.child, &v),
        .@"struct" => |info| if (info.is_tuple) blk: {
            var items: [info.field_types.len]Value = undefined;
            for (info.field_types, &items, 0..) |FT, *out, i| out.* = valueOf(FT, v[i]) orelse break :blk null;
            const final = items;
            break :blk .{ .list = &final };
        } else blk: {
            var fields: [info.field_names.len]Value.Field = undefined;
            for (info.field_names, info.field_types, &fields) |name, FT, *out| {
                out.* = .{ .name = name, .value = valueOf(FT, @field(v, name)) orelse break :blk null };
            }
            const final = fields;
            break :blk .{ .object = &final };
        },
        .@"union" => |info| if (info.tag_type == null) null else blk: {
            const tag = @tagName(v);
            for (info.field_names, info.field_types) |name, FT| {
                if (!std.mem.eql(u8, name, tag)) continue;
                // Explicit: `.name` without payload, `{ name: value }` with one.
                if (FT == void) break :blk if (isExplicit(F)) .{ .enum_literal = name } else null;
                const payload = valueOf(FT, @field(v, name)) orelse break :blk null;
                if (!isExplicit(F)) break :blk payload;
                break :blk .{ .@"union" = .{ .name = name, .val = staticValue(payload) } };
            }
            break :blk null;
        },
        else => null,
    };
}

fn listOf(comptime T: type, comptime items: []const T) ?Value {
    var values: [items.len]Value = undefined;
    for (items, &values) |item, *out| out.* = valueOf(T, item) orelse return null;
    const final = values;
    return .{ .list = &final };
}

fn staticArray(comptime a: anytype) []const u8 {
    return &struct {
        const value = a;
    }.value;
}

test "opaque values into Zig types" {
    const test_types = @import("test_types.zig");
    const Path = struct {
        dir: []const u8,
        name: []const u8,

        pub const sdn_type = &test_types.Path.path_type;
        pub fn fromOpaque(o: *const value_types.Opaque) @This() {
            const data: *const test_types.Path.Data = @ptrCast(@alignCast(o.userdata.?));
            return .{ .dir = data.dir, .name = data.name };
        }
    };
    var host = try test_types.Path.module(testing.allocator);
    defer host.deinit(testing.allocator);
    const C = struct { out: ?Path = null, label: []const u8, view: Value };
    // `.file(...)` is resolved right away, so the document can use it.
    const parsed = try eval(C, testing.allocator,
        \\out: .file("x/a.txt")
        \\label: "$out.name in $out.dir"
        \\view: out
    , .{ .libraries = &.{.{ .name = "host", .module = &host }} });
    defer parsed.deinit();
    try testing.expectEqualStrings("x", parsed.value.out.?.dir);
    try testing.expectEqualStrings("a.txt in x", parsed.value.label);
    try testing.expect(parsed.value.view == .@"opaque");
}

test "fromOpaque may fail" {
    const test_types = @import("test_types.zig");
    const Path = struct {
        name: []const u8,

        pub const sdn_type = &test_types.Path.path_type;
        pub fn fromOpaque(o: *const value_types.Opaque) error{EmptyName}!@This() {
            const data: *const test_types.Path.Data = @ptrCast(@alignCast(o.userdata.?));
            if (data.name.len == 0) return error.EmptyName;
            return .{ .name = data.name };
        }
    };
    const C = struct { a: Path };
    var host = try test_types.Path.module(testing.allocator);
    defer host.deinit(testing.allocator);
    const libraries: []const Module.Named = &.{.{ .name = "host", .module = &host }};
    const parsed = try eval(C, testing.allocator, "a: .file(\"x/b\")", .{ .libraries = libraries });
    defer parsed.deinit();
    try testing.expectEqualStrings("b", parsed.value.a.name);

    var d: Diagnostics = .init(testing.allocator);
    defer d.deinit();
    try testing.expectError(error.InvalidDocument, eval(C, testing.allocator, "a: .file(\"x/\")", .{ .libraries = libraries, .diagnostics = &d }));
    try testing.expectEqualStrings("cannot read Path: EmptyName", d.messages.items[0].text[std.mem.indexOf(u8, d.messages.items[0].text, "cannot").?..]);
}

test "unions chosen by the value and rest arguments" {
    const test_types = @import("test_types.zig");
    const Path = struct {
        name: []const u8,

        pub const sdn_type = &test_types.Path.path_type;
        pub fn fromOpaque(o: *const value_types.Opaque) @This() {
            const data: *const test_types.Path.Data = @ptrCast(@alignCast(o.userdata.?));
            return .{ .name = data.name };
        }
    };
    const Arg = union(enum) {
        text: []const u8,
        path: Path,
        pub const sdn_explicit = false;
    };
    const C = struct { args: []const Arg, one: Arg, label: []const u8 };
    try testing.expect(schemaOf(Arg).isImplicitUnion());

    var host = try test_types.Path.module(testing.allocator);
    defer host.deinit(testing.allocator);
    var d: Diagnostics = .init(testing.allocator);
    defer d.deinit();
    errdefer std.debug.print("{f}", .{d});
    const parsed = try eval(C, testing.allocator,
        \\use host
        \\args: ["a", .file("x/b.txt")]
        \\one: .file("c.txt")
        \\label: host.cat("a", .file("x/b.txt"), "c")
    , .{ .libraries = &.{.{ .name = "host", .module = &host }}, .diagnostics = &d });
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expectEqualStrings("a", v.args[0].text);
    try testing.expectEqualStrings("b.txt", v.args[1].path.name);
    try testing.expectEqualStrings("c.txt", v.one.path.name);
    try testing.expectEqualStrings("a b.txt c", v.label);

    // Values that fit no field.
    const cases = [_]struct { [:0]const u8, []const u8 }{
        .{ "args: [1], one: \"x\", label: \"\"", "1:8: args[0]: expected a string or Path, found an integer\n" },
        .{ "args: [], one: .dir(\"x\"), label: \"\"", "1:11: one: none of a string or Path has an init 'dir'\n" },
        // `cat` converts its arguments with `ctx.expectUnion`.
        .{ "use host, args: [], one: \"x\", label: host.cat(\"a\", true)", "1:38: expected a string or Path, found a bool\n" },
    };
    for (cases) |case| {
        var d2: Diagnostics = .init(testing.allocator);
        defer d2.deinit();
        try testing.expectError(error.InvalidDocument, eval(C, testing.allocator, case[0], .{ .libraries = &.{.{ .name = "host", .module = &host }}, .diagnostics = &d2 }));
        var text: std.Io.Writer.Allocating = .init(testing.allocator);
        defer text.deinit();
        try text.writer.print("{f}", .{d2});
        try testing.expectEqualStrings(case[1], text.written());
    }
}

test "schemas from Zig types" {
    const Mode = enum { fast, safe };
    const S = struct {
        name: []const u8,
        port: u16 = 8080,
        mode: Mode = .safe,
        tags: []const []const u8 = &.{},
        owner: ?[]const u8 = null,
        window: struct { width: u32 = 800 } = .{},
        backend: union(enum) { none, file: []const u8 },

        pub const sdn_docs = .{ .name = "The name." };
    };
    const t = schemaOf(S);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = try @import("libgen.zig").generateSchema(arena.allocator(), t, &.{});
    try testing.expectEqualStrings(
        \\use types
        \\
        \\/// The name.
        \\name: types.string
        \\
        \\port: types.int{ min: 0, max: 65535 } orelse 8080
        \\
        \\mode: types.enum(.fast, .safe) orelse .safe
        \\
        \\tags: types.list(types.string) orelse []
        \\
        \\owner: types.optional(types.string) orelse null
        \\
        \\window: types.struct{
        \\  width: types.int{ min: 0, max: 4294967295 } orelse 800,
        \\} orelse { width: 800 }
        \\
        \\backend: types.union{
        \\  none: types.void,
        \\  file: types.string,
        \\}
        \\
    , text);
}

test "defaults of all kinds" {
    const test_types = @import("test_types.zig");
    const Backend = union(enum) { none, file: []const u8 };
    const Arg = union(enum) {
        text: []const u8,
        count: i64,
        pub const sdn_explicit = false;
    };
    const Path = struct {
        name: []const u8,
        pub const sdn_type = &test_types.Path.path_type;
        pub fn fromOpaque(o: *const value_types.Opaque) @This() {
            const data: *const test_types.Path.Data = @ptrCast(@alignCast(o.userdata.?));
            return .{ .name = data.name };
        }
    };
    const S = struct {
        none: Backend = .none,
        file: Backend = .{ .file = "a.txt" },
        arg: Arg = .{ .count = 3 },
        args: []const Arg = &.{ .{ .text = "x" }, .{ .count = 1 } },
        code: [2]u8 = "ab".*,
        pair: [2]u16 = .{ 1, 2 },
        tuple: struct { u8, []const u8 } = .{ 1, "b" },
        any: Value = .{ .int = 7 },
        // An opaque type: no default in the schema, Zig's default stays.
        path: Path = .{ .name = "zig" },
    };
    const parsed = try eval(S, testing.allocator, "", .{});
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expect(v.none == .none);
    try testing.expectEqualStrings("a.txt", v.file.file);
    try testing.expectEqual(@as(i64, 3), v.arg.count);
    try testing.expectEqualStrings("x", v.args[0].text);
    try testing.expectEqual(@as(i64, 1), v.args[1].count);
    try testing.expectEqualStrings("ab", &v.code);
    try testing.expectEqual([2]u16{ 1, 2 }, v.pair);
    try testing.expectEqualStrings("b", v.tuple[1]);
    try testing.expectEqual(@as(i64, 7), v.any.int);
    try testing.expectEqualStrings("zig", v.path.name);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = try @import("libgen.zig").generateSchema(arena.allocator(), schemaOf(S), &.{});
    for ([_][]const u8{
        "orelse .none",
        "orelse .file(\"a.txt\")",
        "orelse 3\n",
        "orelse [ \"x\", 1 ]",
        "orelse \"ab\"",
        "orelse [ 1, 2 ]",
        "orelse [ 1, \"b\" ]",
        "orelse 7",
    }) |expected| {
        if (std.mem.indexOf(u8, text, expected) == null) {
            std.debug.print("missing `{s}` in:\n{s}\n", .{ expected, text });
            return error.TestUnexpectedResult;
        }
    }
}

test "maps" {
    const Opt = struct { level: u8 = 1 };
    const C = struct {
        env: Map([]const u8) = .empty,
        opts: Map(Opt),
        flags: Map(bool) = .{ .entries = &.{.{ .key = "debug", .value = false }} },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = try @import("libgen.zig").generateSchema(arena.allocator(), schemaOf(C), &.{});
    try testing.expectEqualStrings(
        \\use types
        \\
        \\env: types.map(types.string) orelse {}
        \\
        \\opts: types.map(
        \\  types.struct{
        \\    level: types.int{ min: 0, max: 255 } orelse 1,
        \\  },
        \\)
        \\
        \\flags: types.map(types.bool) orelse { debug: false }
        \\
    , text);

    const parsed = try eval(C, testing.allocator,
        \\env: { HOME: "/home/x", path: "v" }
        \\opts: { a: {}, b: { level: 3 } }
    , .{});
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expectEqual(2, v.env.count());
    try testing.expectEqualStrings("/home/x", v.env.get("HOME").?);
    try testing.expectEqualStrings("v", v.env.entries[1].value);
    try testing.expectEqual(1, v.opts.get("a").?.level);
    try testing.expectEqual(3, v.opts.get("b").?.level);
    try testing.expect(v.flags.get("debug") == false);

    var d: Diagnostics = .init(testing.allocator);
    defer d.deinit();
    try testing.expectError(error.InvalidDocument, eval(C, testing.allocator,
        \\opts: { a: { level: 300 } }
    , .{ .diagnostics = &d }));
    try testing.expect(d.messages.items.len > 0);
}

/// Converts an evaluated value into `T` without a document, e.g. for values
/// from libraries. Memory is allocated in `arena`.
pub fn fromValue(comptime T: type, arena: Allocator, value: Value, diagnostics: ?*Diagnostics) Error!T {
    var c: Converter = .{ .arena = arena, .work = arena, .tree = null, .diagnostics = diagnostics, .ignore_unknown_fields = false };
    return c.convert(T, value);
}

pub const Converter = struct {
    arena: Allocator,
    work: Allocator,
    /// For locating fields in error messages.
    tree: ?*const Ast,
    diagnostics: ?*Diagnostics,
    ignore_unknown_fields: bool,
    path: std.ArrayList(Segment) = .empty,

    const Segment = Ast.PathSegment;

    const ConvertError = Error;

    pub fn fail(c: *Converter, comptime fmt: []const u8, args: anytype) ConvertError {
        if (c.diagnostics) |d| {
            var path: std.Io.Writer.Allocating = .init(c.work);
            Ast.formatPath(c.path.items, &path.writer) catch return error.OutOfMemory;
            const message = try std.fmt.allocPrint(c.work, fmt, args);
            if (path.written().len == 0) {
                try d.add(c.tree, c.locate(), "{s}", .{message});
            } else {
                try d.add(c.tree, c.locate(), "{s}: {s}", .{ path.written(), message });
            }
        }
        return error.InvalidDocument;
    }

    fn locate(c: *const Converter) ?Ast.TokenIndex {
        const tree = c.tree orelse return null;
        return tree.locatePath(c.path.items);
    }

    pub fn convert(c: *Converter, comptime T: type, raw: Value) ConvertError!T {
        const value = raw.resolved();
        if (value == .unknown) return c.fail("the value is only known when the program runs (a library function without `is`)", .{});
        if (T == Value) return c.dupeValue(value);
        // A Zig type for an opaque SDN type: `pub const sdn_type` and
        // `pub fn fromOpaque(*const sdn.Opaque) T` (or `!T`: an error fails
        // the conversion, located). `.file(...)` resolves against the SDN
        // type's inits.
        if (comptime hasSdnType(T)) {
            var v = value;
            if (v == .init_call or v == .enum_literal) {
                var ctx: value_types.Context = .{ .arena = c.arena };
                const created = @import("schema.zig").resolveInit(&ctx, v, T.sdn_type, .fail) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CallFailed => return c.fail("{s}", .{ctx.message orelse "the init failed"}),
                };
                if (created) |new| v = new.resolved();
            }
            if (comptime hasFromSdnValue(T)) {
                return try T.fromSdnValue(c, raw);
            }
            if (v == .@"opaque" and v.@"opaque".typePtr() == T.sdn_type) {
                const result = T.fromOpaque(v.@"opaque");
                if (@typeInfo(@TypeOf(result)) != .error_union) return result;
                return result catch |err| c.fail("cannot read {s}: {t}", .{ T.sdn_type.name, err });
            }
            return c.fail("expected {s}, found {s}", .{ T.sdn_type.name, v.kindName() });
        }
        // A union whose field is chosen by the value's type: the opaque
        // value may be one of the fields.
        if (comptime !isExplicit(T)) return c.convertImplicitUnion(T, value);
        // Other Zig types get the value view of an opaque value (optionals
        // first unwrap, their child may be the opaque type).
        if (value == .@"opaque" and @typeInfo(T) != .optional) {
            var ctx: value_types.Context = .{ .arena = c.arena };
            const view = value.@"opaque".view(&ctx) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CallFailed => return c.fail("{s}", .{ctx.message orelse "the value view failed"}),
            };
            return c.convert(T, view orelse return c.fail("{s} has no value", .{value.kindName()}));
        }
        if (T == Value.Quantity) {
            if (value != .quantity) return c.mismatch("a quantity", value);
            return value.quantity;
        }
        if (comptime isMap(T)) {
            if (value != .object) return c.mismatch("an object", value);
            const entries = try c.arena.alloc(T.Entry, value.object.len);
            for (value.object, entries) |f, *out| {
                try c.path.append(c.work, .{ .field = f.name });
                out.* = .{ .key = try c.arena.dupe(u8, f.name), .value = try c.convert(T.sdn_map_value, f.value) };
                _ = c.path.pop();
            }
            return .{ .entries = entries };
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
                    .init_call => |call| return try c.callDecl(T, info.decl_names, call.*),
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
                .init_call => |call| c.callDecl(T, info.decl_names, call.*),
                else => c.mismatch(if (info.is_tuple) "a list" else "an object", value),
            },
            .@"union" => |info| {
                if (info.tag_type == null) @compileError("sdn.eval: untagged union " ++ @typeName(T) ++ " is not supported");
                return switch (value) {
                    .object => |fields| c.convertUnion(T, info, fields),
                    .@"union" => |u| inline for (info.field_names, info.field_types) |name, F| {
                        if (std.mem.eql(u8, name, u.name)) {
                            try c.path.append(c.work, .{ .field = u.name });
                            defer _ = c.path.pop();
                            if (F == void) {
                                if (u.val.* != .null) return c.fail("'{s}' has no payload, use .{s}", .{ name, name });
                                return @unionInit(T, name, {});
                            }
                            return @unionInit(T, name, try c.convert(F, u.val.*));
                        }
                    } else return c.fail("{s} has no field '{s}'", .{ @typeName(T), u.name }),

                    .enum_literal => |name| blk: {
                        inline for (info.field_names, info.field_types) |field_name, F| {
                            if (F == void and std.mem.eql(u8, field_name, name)) break :blk @unionInit(T, field_name, {});
                        }
                        break :blk try c.declValue(T, info.decl_names, name) orelse
                            c.fail("{s} has no field without payload named '{s}'", .{ @typeName(T), name });
                    },
                    .init_call => |call| c.callDecl(T, info.decl_names, call.*),
                    else => c.mismatch("a union value (`.name(value)`) or an object with one field", value),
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

    pub fn mismatch(c: *Converter, comptime expected: []const u8, found: Value) ConvertError {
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

    fn convertImplicitUnion(c: *Converter, comptime T: type, raw: Value) ConvertError!T {
        const schema_mod = @import("schema.zig");
        const t = comptime schemaOf(T);
        var v = raw;
        // `.file("x")`: an init of one of the fields' types.
        if (v == .init_call or v == .enum_literal) {
            var ctx: value_types.Context = .{ .arena = c.arena };
            const created = schema_mod.resolveInit(&ctx, v, t, .fail) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CallFailed => return c.fail("{s}", .{ctx.message orelse "the init failed"}),
            };
            if (created) |new| v = new.resolved();
        }
        const member = schema_mod.memberFor(t.kind.@"union", v) orelse
            return c.fail("expected {s}, found {s}", .{ try schema_mod.describeAlloc(c.arena, t), v.kindName() });
        inline for (@typeInfo(T).@"union".field_names, @typeInfo(T).@"union".field_types) |name, F| {
            if (std.mem.eql(u8, name, member.name)) return @unionInit(T, name, try c.convert(F, v));
        }
        unreachable;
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
    fn callDecl(c: *Converter, comptime T: type, comptime decl_names: []const [:0]const u8, call: Value.InitCall) ConvertError!T {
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
            .init_call => |call| blk: {
                const copy = try c.arena.create(Value.InitCall);
                const args = try c.arena.alloc(Value, call.args.len);
                for (call.args, args) |arg, *out| out.* = try c.dupeValue(arg);
                copy.* = .{ .name = try c.arena.dupe(u8, call.name), .args = args };
                break :blk .{ .init_call = copy };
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
    // `.name(value)`, `.name()` for a field without payload.
    try check("b: .file(\"x.log\")", .file);
    try check("b: .none()", .none);
    try expectEvalErrorContains(struct { b: B }, "b{ file: \"a\", none: null }", "b: expected an object with exactly one field");
    try expectEvalErrorContains(struct { b: B }, "b: .nope(1)", "Backend has no function 'nope' that returns it");
    try expectEvalErrorContains(struct { b: B }, "b: .none(1)", "'none' has no payload, use .none");
    try expectEvalErrorContains(struct { b: B }, "b: .file()", "expected 1 argument for 'file', found 0");
    // The document can read the payload.
    const parsed = try eval(struct { b: B, name: []const u8 }, testing.allocator, "b: .file(\"x.log\")\nname: b.file", .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("x.log", parsed.value.name);
}

/// An opaque type that converts from strings and `DataSource` values, and
/// into strings.
const CoercedSource = struct {
    path: []const u8,

    pub const sdn_type = &source_type;
    const source_type: Type = .@"opaque"("Src", "A source.", &.{}, .{ .coercions = &.{
        .from(&.string, fromString),
        .from(&@import("schema.zig").data_source, fromDataSource),
        .to(&.string, toString),
    } });

    pub fn fromOpaque(o: *const value_types.Opaque) CoercedSource {
        return @as(*const CoercedSource, @ptrCast(@alignCast(o.userdata.?))).*;
    }

    fn fromString(ctx: *value_types.Context, v: Value) value_types.Error!Value {
        if (v.string.len == 0) return ctx.fail("a source needs a path", .{});
        return .{ .@"opaque" = try ctx.makeOpaque(CoercedSource, .{ .path = v.string }) };
    }

    fn fromDataSource(ctx: *value_types.Context, v: Value) value_types.Error!Value {
        const path = @import("schema.zig").sourcePath(v).?;
        return .{ .@"opaque" = try ctx.makeOpaque(CoercedSource, .{ .path = try std.fmt.allocPrint(ctx.arena, "file:{s}", .{path}) }) };
    }

    fn toString(_: *value_types.Context, v: Value) value_types.Error!Value {
        return .{ .string = fromOpaque(v.@"opaque").path };
    }
};

test "opaque types convert from and into other types" {
    const C = struct {
        a: CoercedSource,
        b: CoercedSource,
        text: []const u8,
        as_string: []const u8,
        list: []const CoercedSource = &.{},
    };
    const parsed = try eval(C, testing.allocator,
        \\a: "x.txt"
        \\b: .file("y.txt")
        \\text: "from $a"
        \\as_string: b
        \\list: ["z", .file("w")]
    , .{});
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expectEqualStrings("x.txt", v.a.path);
    // `.file` is an init of `DataSource`, which converts into the type.
    try testing.expectEqualStrings("file:y.txt", v.b.path);
    try testing.expectEqualStrings("from x.txt", v.text);
    try testing.expectEqualStrings("file:y.txt", v.as_string);
    try testing.expectEqualStrings("z", v.list[0].path);
    try testing.expectEqualStrings("file:w", v.list[1].path);

    try expectEvalErrorContains(C, "a: \"\"\nb: \"x\"\ntext: \"\"\nas_string: \"\"", "a source needs a path");
    try expectEvalErrorContains(C, "a: 1\nb: \"x\"\ntext: \"\"\nas_string: \"\"", "a: expected Src, found an integer");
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
    var host: Module = .{};
    defer host.deinit(testing.allocator);
    try host.put(testing.allocator, "version", .{ .int = 3 }, "");

    const S = struct { v: u8, pi: f64 };
    const parsed = try eval(S, testing.allocator, "use host, use std, v: host.version, pi: std.math.pi", .{
        .libraries = &.{.{ .name = "host", .module = &host }},
    });
    defer parsed.deinit();
    try testing.expectEqual(@as(u8, 3), parsed.value.v);

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidDocument, eval(struct { v: u8 }, testing.allocator, "use std, v: 1", .{ .add_std = false, .diagnostics = &diag }));
    try testing.expectEqualStrings("unknown library 'std'", diag.messages.items[0].text);
}

test "the document's schema has no effect" {
    // `T` is the schema; the document's isn't even read.
    const parsed = try eval(struct { a: u8 }, testing.allocator, "use std.schema(.file(\"x.sdn\"))\na: 1", .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(u8, 1), parsed.value.a);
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
