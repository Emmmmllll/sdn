//! Writes a loaded library as a library file (`use lib`), e.g. for
//! libraries implemented in Zig like `std`. Used by `sdn lib <name>` and by
//! the language server to show libraries that have no file.
//!
//! Functions become `lib.function{ params: [...], returns: ... }` (without
//! `run`: they are implemented by the program), units `lib.unit{ ... }`,
//! nested libraries objects or `lib.module{ ... }`. Docs become `///`
//! comments.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Module = @import("Module.zig");
const Ast = @import("Ast.zig");
const render = @import("render.zig");
const convert = @import("convert.zig");
const schema = @import("schema.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Type = value_types.Type;
const Opaque = value_types.Opaque;

/// Where a member's name was written. 0-based; columns in bytes.
pub const Position = struct {
    /// The dotted path of the member inside the library, e.g. `math.pow`.
    path: []const u8,
    line: u32,
    column: u32,
    end_column: u32,
};

pub const Result = struct {
    text: []const u8,
    positions: []const Position,

    pub fn find(result: Result, path: []const u8) ?Position {
        for (result.positions) |p| if (std.mem.eql(u8, p.path, path)) return p;
        return null;
    }
};

/// Writes `lib` (imported as `name`) as a formatted library file.
pub fn generate(arena: Allocator, name: []const u8, lib: *const Module) Allocator.Error!Result {
    return generateWith(arena, name, lib, &.{});
}

/// Like `generate`; opaque types of `others` are written by their path,
/// with a `use` for their library (library files see the libraries loaded
/// before them).
pub fn generateWith(arena: Allocator, name: []const u8, lib: *const Module, others: []const Module.Named) Allocator.Error!Result {
    var body: Writer.Allocating = .init(arena);
    var g: Generator = .{ .arena = arena, .out = &body };
    try g.collectTypes(lib, "");
    for (others) |other| try g.collectTypes(other.module, other.name);
    g.members(lib, 0) catch return error.OutOfMemory;
    var out: Writer.Allocating = .init(arena);
    g.header(&out.writer, name, lib, others) catch return error.OutOfMemory;
    out.writer.writeAll(body.written()) catch return error.OutOfMemory;

    // Format it like `sdn fmt`, then find the names in the result.
    const raw = try arena.dupeSentinel(u8, out.written(), 0);
    var raw_tree = try Ast.parse(arena, raw);
    var report: render.Report = .{};
    const formatted = render.format(arena, &raw_tree, &report) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Shouldn't happen; keep the unformatted text then.
        else => return .{ .text = out.written(), .positions = g.positions.items },
    };
    const source = try arena.dupeSentinel(u8, formatted, 0);
    const tree = try Ast.parse(arena, source);
    var positions: std.ArrayList(Position) = .empty;
    var path: std.ArrayList([]const u8) = .empty;
    try collectPositions(arena, &tree, tree.rootItems(), &path, &positions);
    return .{ .text = formatted, .positions = positions.items };
}

/// Writes `t` (a struct) as a formatted schema file. Opaque types of
/// `libraries` are written by their path, with a `use` for their library.
pub fn generateSchema(arena: Allocator, t: *const Type, libraries: []const Module.Named) Allocator.Error![]const u8 {
    var body: Writer.Allocating = .init(arena);
    var g: Generator = .{ .arena = arena, .out = &body };
    for (libraries) |lib| try g.collectTypes(lib.module, lib.name);
    var out: Writer.Allocating = .init(arena);
    g.writeSchema(&out.writer, t, libraries) catch return error.OutOfMemory;

    const raw = try arena.dupeSentinel(u8, out.written(), 0);
    var tree = try Ast.parse(arena, raw);
    var report: render.Report = .{};
    return render.format(arena, &tree, &report) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => out.written(),
    };
}

/// The positions of the field names in a library file: root fields, nested
/// objects and `lib.module{ members{ ... } }`.
fn collectPositions(
    arena: Allocator,
    tree: *const Ast,
    items: []const Ast.Node.Index,
    path: *std.ArrayList([]const u8),
    positions: *std.ArrayList(Position),
) Allocator.Error!void {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    for (items) |item| {
        if (tags[item] != .field) continue;
        const token = main_tokens[item];
        try path.append(arena, tree.identifierName(token));
        defer _ = path.pop();
        const loc = tree.tokenLocation(token);
        try positions.append(arena, .{
            .path = try std.mem.join(arena, ".", path.items),
            .line = loc.line,
            .column = loc.column,
            .end_column = loc.column + @as(u32, @intCast(tree.tokenSlice(token).len)),
        });
        var value = datas[item].lhs;
        if (tags[value] == .call_object) {
            for (tree.containerItems(datas[value].rhs)) |option| {
                if (tags[option] != .field) continue;
                const option_name = tree.identifierName(main_tokens[option]);
                var option_value = datas[option].lhs;
                // `lib.module{ members{ ... } }`: the members are the module's.
                if (std.mem.eql(u8, option_name, "members")) {
                    value = option_value;
                    continue;
                }
                // `lib.opaque{ decls{ ... }, methods{ ... }, value: types.struct{ ... } }`:
                // `Path.decls.file`, `Path.methods.join`, `Path.value.dir`.
                if (tags[option_value] == .call_object) option_value = datas[option_value].rhs;
                if (tags[option_value] != .object) continue;
                try path.append(arena, option_name);
                defer _ = path.pop();
                try collectPositions(arena, tree, tree.containerItems(option_value), path, positions);
            }
        }
        if (tags[value] == .object) try collectPositions(arena, tree, tree.containerItems(value), path, positions);
    }
}

const Generator = struct {
    arena: Allocator,
    out: *Writer.Allocating,
    positions: std.ArrayList(Position) = .empty,
    path: std.ArrayList([]const u8) = .empty,
    /// Where opaque types are declared: `Path`, `fs.Path`, `pkg.Path`.
    type_paths: std.AutoHashMapUnmanaged(*const Type, Located) = .empty,
    /// The opaque type being declared: written as `lib.self`.
    self: ?*const Type = null,
    /// Libraries whose types were written (for `use` lines in schemas).
    used_libraries: std.StringHashMapUnmanaged(void) = .empty,

    const Located = struct { path: []const u8, library: []const u8 };

    /// Records the paths of the opaque types in `lib`.
    fn collectTypes(g: *Generator, lib: *const Module, prefix: []const u8) Allocator.Error!void {
        const library = if (std.mem.indexOfScalar(u8, prefix, '.')) |dot| prefix[0..dot] else prefix;
        for (lib.members.keys(), lib.members.values()) |name, member| {
            const path = if (prefix.len == 0) name else try std.fmt.allocPrint(g.arena, "{s}.{s}", .{ prefix, name });
            switch (member.value) {
                .type => |t| if (t.kind == .@"opaque" and !g.type_paths.contains(t)) {
                    try g.type_paths.put(g.arena, t, .{ .path = path, .library = library });
                },
                .module => |nested| try g.collectTypes(nested, path),
                else => {},
            }
        }
    }

    /// The fields of `t` go to the generator's output, then `out` gets the
    /// header with the `use` lines and that body.
    fn writeSchema(g: *Generator, out: *Writer, t: *const Type, libraries: []const Module.Named) Error!void {
        const fields = switch (t.kind) {
            .@"struct" => |fields| fields,
            else => &[_]Type.Field{.{ .name = "value", .type = t }},
        };
        for (fields) |f| {
            try g.w().writeByte('\n');
            try g.docLines(f.doc, "///", 0);
            try convert.writeSdnName(g.w(), f.name);
            try g.w().writeAll(": ");
            try g.fieldType(&f, 0);
            try g.w().writeByte('\n');
        }
        if (t.doc.len != 0) try g.docLinesTo(out, t.doc, "//!");
        try out.writeAll("use types\n");
        // The libraries whose types are used.
        for (libraries) |lib| if (g.used_libraries.contains(lib.name)) try out.print("use {s}\n", .{lib.name});
        try out.writeAll(g.out.written());
    }

    fn docLinesTo(_: *Generator, out: *Writer, text: []const u8, prefix: []const u8) Error!void {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (line.len == 0) try out.print("{s}\n", .{prefix}) else try out.print("{s} {s}\n", .{ prefix, line });
        }
    }

    const Error = Writer.Error || Allocator.Error;

    fn w(g: *Generator) *Writer {
        return &g.out.writer;
    }

    fn indent(g: *Generator, depth: usize) Error!void {
        try g.w().splatByteAll(' ', depth * 2);
    }

    /// `text` as comment lines with `prefix` (`///` or `//!`).
    fn docLines(g: *Generator, text: []const u8, prefix: []const u8, depth: usize) Error!void {
        if (text.len == 0) return;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            try g.indent(depth);
            if (line.len == 0) try g.w().print("{s}\n", .{prefix}) else try g.w().print("{s} {s}\n", .{ prefix, line });
        }
    }

    /// The doc, `use` lines and the library's own value (as a comment).
    fn header(g: *Generator, out: *Writer, name: []const u8, lib: *const Module, others: []const Module.Named) Error!void {
        if (lib.doc.len != 0) {
            try g.docLinesTo(out, lib.doc, "//!");
            try out.writeAll("//!\n");
        }
        try out.print("//! Generated from the library `{s}`. Functions are implemented by the\n//! program that provides it.\n", .{name});
        try out.writeAll("use lib\nuse types\n");
        for (others) |other| if (g.used_libraries.contains(other.name)) try out.print("use {s}\n", .{other.name});
        if (lib.value) |own| {
            // Written by the generator's value writer into a scratch buffer.
            var scratch: Writer.Allocating = .init(g.arena);
            var inner: Generator = .{ .arena = g.arena, .out = &scratch };
            try inner.value(own, 0);
            try out.print("\n// The library's own value:\n// {s}\n", .{scratch.written()});
        }
    }

    fn members(g: *Generator, lib: *const Module, depth: usize) Error!void {
        for (lib.members.keys(), lib.members.values()) |name, member| {
            try g.w().writeByte('\n');
            try g.docLines(member.doc, "///", depth);
            try g.indent(depth);

            // Remember where the name is.
            try g.path.append(g.arena, name);
            defer _ = g.path.pop();
            const written = g.out.written();
            const line_start = if (std.mem.lastIndexOfScalar(u8, written, '\n')) |i| i + 1 else 0;
            const column: u32 = @intCast(written.len - line_start);
            try convert.writeSdnName(g.w(), name);
            try g.positions.append(g.arena, .{
                .path = try std.mem.join(g.arena, ".", g.path.items),
                .line = @intCast(std.mem.count(u8, written, "\n")),
                .column = column,
                .end_column = @intCast(g.out.written().len - line_start),
            });

            switch (member.value) {
                .module => |nested| if (nested.value) |own| {
                    try g.w().writeAll(": lib.module{\n");
                    try g.indent(depth + 1);
                    try g.w().writeAll("value: ");
                    try g.value(own, depth + 1);
                    try g.w().writeAll(",\n");
                    try g.indent(depth + 1);
                    try g.w().writeAll("members{");
                    try g.members(nested, depth + 2);
                    try g.indent(depth + 1);
                    try g.w().writeAll("},\n");
                    try g.indent(depth);
                    try g.w().writeAll("}");
                } else {
                    try g.w().writeAll("{");
                    try g.members(nested, depth + 1);
                    try g.indent(depth);
                    try g.w().writeAll("}");
                },
                // The declaration of an opaque type (not an alias of one).
                .type => |t| if (t.kind == .@"opaque" and g.isDeclaredAt(t)) {
                    try g.w().writeAll(": ");
                    try g.opaqueDeclaration(t, depth);
                } else {
                    try g.w().writeAll(": ");
                    try g.typeExpr(t, depth);
                },
                else => {
                    try g.w().writeAll(": ");
                    try g.value(member.value, depth);
                },
            }
            try g.w().writeAll(if (depth == 0) "\n" else ",\n");
        }
    }

    /// Whether `t` is declared at the member being written.
    fn isDeclaredAt(g: *Generator, t: *const Type) bool {
        const located = g.type_paths.get(t) orelse return false;
        var buffer: [256]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buffer);
        const here = std.mem.join(fba.allocator(), ".", g.path.items) catch return false;
        return std.mem.eql(u8, located.path, here);
    }

    /// `lib.opaque{ decls{ ... }, methods{ ... }, value: T, from: [...], to: [...] }`.
    fn opaqueDeclaration(g: *Generator, t: *const Type, depth: usize) Error!void {
        const out = g.w();
        const outer = g.self;
        g.self = t;
        defer g.self = outer;
        const info = t.kind.@"opaque";
        try out.writeAll("lib.opaque{\n");
        for ([_]enum { decls, methods }{ .decls, .methods }) |group| {
            const list = switch (group) {
                .decls => t.decls,
                .methods => info.methods,
            };
            if (list.len == 0) continue;
            try g.indent(depth + 1);
            try out.print("{t}{{\n", .{group});
            for (list) |m| {
                try g.docLines(m.doc, "///", depth + 2);
                try g.indent(depth + 2);
                try convert.writeSdnName(out, m.name);
                try out.writeAll(": ");
                if (m.value == .function) {
                    const f = m.value.function;
                    // Inits return the type; methods get the value first.
                    const params = if (f.params) |p|
                        (if (group == .methods and p.len > 0) p[1..] else p)
                    else
                        &[_]*const Type{};
                    try out.writeAll("lib.function{ params: [");
                    for (params, 0..) |p, i| {
                        try out.writeAll(if (i == 0) " " else ", ");
                        try g.typeExpr(p, depth + 2);
                    }
                    try out.writeAll(if (params.len == 0) "]" else " ]");
                    if (f.rest) |r| {
                        try out.writeAll(", rest: ");
                        try g.typeExpr(r, depth + 2);
                    }
                    if (group == .methods) if (f.returns) |r| {
                        try out.writeAll(", returns: ");
                        try g.typeExpr(r, depth + 2);
                    };
                    try out.writeAll(" }");
                } else if (group == .decls) {
                    // A constant of the type, e.g. `.default`.
                    try out.writeAll("lib.opaque_constant");
                } else {
                    try out.writeAll("null // a constant: ");
                    try g.value(m.value, depth + 2);
                }
                try out.writeAll(",\n");
            }
            try g.indent(depth + 1);
            try out.writeAll("},\n");
        }
        if (info.value_type) |vt| {
            try g.indent(depth + 1);
            try out.writeAll("value: ");
            try g.typeExpr(vt, depth + 1);
            try out.writeAll(",\n");
        }
        // The types it converts from and into; the value view is `value`.
        for ([_]Opaque.Coercion.Kind{ .from, .to }) |kind| {
            var first = true;
            for (info.coercions) |c| {
                if (c.kind != kind) continue;
                if (kind == .to and info.value_type != null and c.type.sameAs(info.value_type.?)) continue;
                if (first) {
                    try g.indent(depth + 1);
                    try out.print("{t}: [ ", .{kind});
                } else try out.writeAll(", ");
                first = false;
                try g.typeExpr(c.type, depth + 1);
            }
            if (!first) try out.writeAll(" ],\n");
        }
        try g.indent(depth);
        try out.writeAll("}");
    }

    fn value(g: *Generator, v: Value, depth: usize) Error!void {
        const out = g.w();
        switch (v) {
            .null => try out.writeAll("null"),
            .bool => |b| try out.writeAll(if (b) "true" else "false"),
            .int => |i| try out.print("{d}", .{i}),
            // `.num(5)`; `.none` for a field without payload.
            .@"union" => |u| {
                try out.writeByte('.');
                try convert.writeSdnName(out, u.name);
                if (u.val.* != .null) {
                    try out.writeByte('(');
                    try g.value(u.val.*, depth);
                    try out.writeByte(')');
                }
            },
            .float => |f| if (std.math.isFinite(f)) try convert.writeFloat(out, f) else try out.writeAll("null // not finite"),
            .string => |s| try convert.writeSdnString(out, s),
            .enum_literal => |name| {
                try out.writeByte('.');
                try convert.writeSdnName(out, name);
            },
            .quantity => |q| {
                // Needs a `use` for the unit; written as a comment.
                try out.writeAll("null // ");
                try out.print("{f}", .{@import("Eval.zig").fmtScalar(v)});
                _ = q;
            },
            .list => |items| {
                try out.writeAll("[ ");
                for (items, 0..) |item, i| {
                    if (i != 0) try out.writeAll(", ");
                    try g.value(item, depth);
                }
                try out.writeAll(" ]");
            },
            .object => |fields| {
                try out.writeAll("{ ");
                for (fields, 0..) |f, i| {
                    if (i != 0) try out.writeAll(", ");
                    try convert.writeSdnName(out, f.name);
                    try out.writeAll(": ");
                    try g.value(f.value, depth);
                }
                try out.writeAll(" }");
            },
            .function => |f| {
                try out.writeAll("lib.function{");
                var first = true;
                if (f.params) |params| {
                    try out.writeAll(" params: [");
                    for (params, 0..) |p, i| {
                        try out.writeAll(if (i == 0) " " else ", ");
                        try g.typeExpr(p, depth);
                    }
                    try out.writeAll(if (params.len == 0) "]" else " ]");
                    first = false;
                }
                if (f.rest) |r| {
                    try out.writeAll(if (first) " rest: " else ", rest: ");
                    try g.typeExpr(r, depth);
                    first = false;
                }
                if (f.returns) |r| {
                    try out.writeAll(if (first) " returns: " else ", returns: ");
                    try g.typeExpr(r, depth);
                    first = false;
                }
                try out.writeAll(if (first) "}" else " }");
            },
            .unit => |u| {
                try out.print("lib.unit{{ dimension: ", .{});
                try convert.writeSdnString(out, u.dimension);
                if (u.factor) |factor| {
                    try out.writeAll(", factor: ");
                    try convert.writeFloat(out, factor);
                }
                try out.writeAll(" }");
            },
            .type => |t| try g.typeExpr(t, depth),
            .field_type => |f| try g.fieldType(f, depth),
            .module => try out.writeAll("null // a library"),
            .@"opaque" => |o| try out.print("null // {s}", .{o.typePtr().name}),
            .init_call => |call| {
                try out.print(".{s}(", .{call.name});
                for (call.args, 0..) |arg, i| {
                    if (i != 0) try out.writeAll(", ");
                    try g.value(arg, depth);
                }
                try out.writeAll(")");
            },
            .unknown => try out.writeAll("null // only known when the program runs"),
        }
    }

    /// A `types` expression for `t`.
    /// `T` or `T orelse default`.
    fn fieldType(g: *Generator, f: *const Type.Field, depth: usize) Error!void {
        try g.typeExpr(f.type, depth);
        if (f.default) |default| {
            try g.w().writeAll(" orelse ");
            try g.value(default.*, depth);
        }
    }

    fn typeExpr(g: *Generator, t: *const Type, depth: usize) Error!void {
        const out = g.w();
        // Named types of the `types` library.
        if (t == &schema.data_source) return out.writeAll("types.DataSource");
        switch (t.kind) {
            .any => try out.writeAll("types.any"),
            .bool => try out.writeAll("types.bool"),
            .string => try out.writeAll("types.string"),
            .float => try out.writeAll("types.float"),
            .number => try out.writeAll("types.number"),
            .void => try out.writeAll("types.void"),
            .type => try out.writeAll("types.type"),
            .function => |f| {
                try out.writeAll("types.function{");
                if (f.params) |params| {
                    try out.writeAll(" params: [");
                    for (params, 0..) |p, i| {
                        try out.writeAll(if (i == 0) " " else ", ");
                        try g.typeExpr(p, depth);
                    }
                    try out.writeAll(if (params.len == 0) "]" else " ]");
                    if (f.returns != null) try out.writeAll(",");
                }
                if (f.returns) |r| {
                    try out.writeAll(" returns: ");
                    try g.typeExpr(r, depth);
                }
                try out.writeAll(" }");
            },
            .nothing => try out.writeAll("types.nothing"),
            .int => |range| {
                try out.writeAll("types.int");
                if (range.min != null or range.max != null) {
                    try out.writeAll("{ ");
                    if (range.min) |min| try out.print("min: {d}{s}", .{ min, if (range.max != null) ", " else "" });
                    if (range.max) |max| try out.print("max: {d}", .{max});
                    try out.writeAll(" }");
                }
            },
            .@"enum" => |names| {
                try out.writeAll("types.enum(");
                for (names, 0..) |name, i| {
                    try out.writeAll(if (i == 0) "." else ", .");
                    try convert.writeSdnName(out, name);
                }
                try out.writeAll(")");
            },
            .list => |element| {
                try out.writeAll("types.list(");
                try g.typeExpr(element, depth);
                try out.writeAll(")");
            },
            .optional => |inner| {
                try out.writeAll("types.optional(");
                try g.typeExpr(inner, depth);
                try out.writeAll(")");
            },
            .map => |element| {
                try out.writeAll("types.map(");
                try g.typeExpr(element, depth);
                try out.writeAll(")");
            },
            .quantity => |q| {
                try out.writeAll("types.quantity{");
                if (q.dimension) |d| {
                    try out.writeAll(" dimension: ");
                    try convert.writeSdnString(out, d);
                    try out.writeAll(" ");
                }
                try out.writeAll("}");
            },
            .@"struct", .@"union" => |fields| {
                try out.writeAll(if (t.kind == .@"struct") "types.struct{" else "types.union{");
                if (!t.explicit) {
                    try out.writeByte('\n');
                    try g.indent(depth + 1);
                    try out.writeAll("explicit: false,");
                }
                // Fields with docs go on their own lines.
                for (fields) |f| {
                    try out.writeByte('\n');
                    try g.docLines(f.doc, "///", depth + 1);
                    try g.indent(depth + 1);
                    try convert.writeSdnName(out, f.name);
                    try out.writeAll(": ");
                    try g.fieldType(&f, depth + 1);
                    try out.writeAll(",");
                }
                if (fields.len != 0) {
                    try out.writeByte('\n');
                    try g.indent(depth);
                }
                try out.writeAll("}");
            },
            .@"opaque" => if (g.self == t) {
                try out.writeAll("lib.self");
            } else if (g.type_paths.get(t)) |located| {
                if (located.library.len != 0) try g.used_libraries.put(g.arena, located.library, {});
                try out.writeAll(located.path);
                // Not from a known library: only "any value" can be written (a
                // `//` comment would swallow the rest of the line).
            } else try out.writeAll("types.any"),
        }
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const stdlib = @import("stdlib.zig");
const libfile = @import("libfile.zig");

test "opaque types round trip through library files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var types_lib = try schema.createTypesLibrary(testing.allocator);
    defer types_lib.deinit(testing.allocator);
    var lib_lib = try libfile.createLibLibrary(testing.allocator);
    defer lib_lib.deinit(testing.allocator);
    const builtins: []const Module.Named = &.{ .{ .name = "types", .module = &types_lib }, .{ .name = "lib", .module = &lib_lib } };

    // A host library implemented in Zig, written as a declaration.
    var host = try @import("test_types.zig").Path.module(testing.allocator);
    defer host.deinit(testing.allocator);
    const result = try generate(a, "host", &host);
    try testing.expect(std.mem.indexOf(u8, result.text,
        \\Path: lib.opaque{
        \\  decls{
        \\    /// A file path.
        \\    file: lib.function{ params: [ types.string ] },
        \\  },
        \\  methods{
        \\    join: lib.function{ params: [ types.string ], returns: lib.self },
        \\  },
        \\  value: types.struct{
        \\    dir: types.string,
        \\    name: types.string,
        \\  },
        \\  to: [ types.string ],
        \\}
    ) != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "open: lib.function{ params: [ Path ], returns: types.string }") != null);

    // It loads again, with the same shape.
    var message: []const u8 = "";
    const loaded = libfile.load(a, try a.dupeSentinel(u8, result.text, 0), "host.sdn", builtins, &message) catch |err| {
        std.debug.print("{s}\n{s}\n", .{ message, result.text });
        return err;
    };
    const path_type = loaded.get("Path").?.value.type;
    try testing.expectEqualStrings("Path", path_type.name);
    try testing.expect(path_type.kind.@"opaque".findMethod("join").?.value.function.returns.? == path_type);
    try testing.expect(loaded.get("open").?.value.function.params.?[0] == path_type);

    // A schema using the type names it through its library.
    const s: Type = .@"struct"("", &.{
        .{ .name = "src", .type = path_type, .doc = "The source." },
        .{ .name = "port", .type = &comptime Type.int(.{ .min = 1 }), .default = &.{ .int = 80 } },
    });
    const text = try generateSchema(a, &s, &.{.{ .name = "host", .module = loaded }});
    try testing.expectEqualStrings(
        \\use types
        \\use host
        \\
        \\/// The source.
        \\src: host.Path
        \\
        \\port: types.int{ min: 1 } orelse 80
        \\
    , text);
}

test "generated std is a valid library file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    const result = try generate(a, "std", &std_lib);

    // It loads as a library file with the same members.
    var types_lib = try schema.createTypesLibrary(testing.allocator);
    defer types_lib.deinit(testing.allocator);
    var lib_lib = try libfile.createLibLibrary(testing.allocator);
    defer lib_lib.deinit(testing.allocator);
    var message: []const u8 = "";
    const source = try a.dupeSentinel(u8, result.text, 0);
    const loaded = libfile.load(a, source, "std.sdn", &.{
        .{ .name = "types", .module = &types_lib },
        .{ .name = "lib", .module = &lib_lib },
    }, &message) catch |err| {
        std.debug.print("{s}\n{s}\n", .{ message, result.text });
        return err;
    };
    try testing.expect(loaded.get("math").?.value.module.get("pow").?.value == .function);
    try testing.expectEqual(@as(?f64, 0.01), loaded.get("units").?.value.module.get("cm").?.value.unit.factor);
    try testing.expectEqualStrings("`pow(base, exponent)`", loaded.get("math").?.value.module.get("pow").?.doc);

    // Positions point at the names.
    const pow = result.find("math.pow").?;
    var lines_it = std.mem.splitScalar(u8, result.text, '\n');
    var i: u32 = 0;
    const line = while (lines_it.next()) |l| : (i += 1) {
        if (i == pow.line) break l;
    } else unreachable;
    try testing.expectEqualStrings("pow", line[pow.column..pow.end_column]);

    // It is formatted.
    var tree = try Ast.parse(a, source);
    var report: render.Report = .{};
    try testing.expectEqualStrings(result.text, try render.format(a, &tree, &report));
}

test "constant decls round trip as lib.opaque_constant" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var types_lib = try schema.createTypesLibrary(testing.allocator);
    defer types_lib.deinit(testing.allocator);
    var lib_lib = try libfile.createLibLibrary(testing.allocator);
    defer lib_lib.deinit(testing.allocator);
    const builtins: []const Module.Named = &.{ .{ .name = "types", .module = &types_lib }, .{ .name = "lib", .module = &lib_lib } };

    const Step = struct {
        const t: Type = .@"opaque"("Step", "", &.{.{ .name = "default", .value = .{ .@"opaque" = &.of(&t, null) } }}, .{});
    };
    var host: Module = .{};
    defer host.deinit(testing.allocator);
    try host.put(testing.allocator, "Step", .{ .type = &Step.t }, "");
    const result = try generate(a, "host", &host);
    try testing.expect(std.mem.indexOf(u8, result.text,
        \\Step: lib.opaque{
        \\  decls{
        \\    default: lib.opaque_constant,
        \\  },
        \\}
    ) != null);

    var message: []const u8 = "";
    const loaded = libfile.load(a, try a.dupeSentinel(u8, result.text, 0), "host.sdn", builtins, &message) catch |err| {
        std.debug.print("{s}\n{s}\n", .{ message, result.text });
        return err;
    };
    const step_type = loaded.get("Step").?.value.type;
    const default = step_type.findInitDecl("default").?.value;
    try testing.expect(default == .unknown and default.unknown == step_type);
}
