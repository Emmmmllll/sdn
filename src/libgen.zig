//! Writes a loaded library as a library file (`use lib`), e.g. for
//! libraries implemented in Zig like `std`. Used by `sdn lib <name>` and by
//! the language server to show libraries that have no file.
//!
//! Functions become `lib.function{ params: [...], returns: ... }` (without
//! `run`: they are implemented by the program), units `lib.unit{ ... }`,
//! nested libraries objects or `lib.namespace{ ... }`. Docs become `///`
//! comments.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Library = @import("Library.zig");
const Ast = @import("Ast.zig");
const render = @import("render.zig");
const convert = @import("convert.zig");
const schema = @import("schema.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Type = value_types.Type;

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
pub fn generate(arena: Allocator, name: []const u8, lib: *const Library) Allocator.Error!Result {
    var out: Writer.Allocating = .init(arena);
    var g: Generator = .{ .arena = arena, .out = &out };
    g.write(name, lib) catch return error.OutOfMemory;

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

/// The positions of the field names in a library file: root fields, nested
/// objects and `lib.namespace{ members{ ... } }`.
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
                if (tags[option] == .field and std.mem.eql(u8, tree.identifierName(main_tokens[option]), "members")) value = datas[option].lhs;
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

    fn write(g: *Generator, name: []const u8, lib: *const Library) Error!void {
        try g.docLines(lib.doc, "//!", 0);
        if (lib.doc.len != 0) try g.w().writeAll("//!\n");
        try g.w().print("//! Generated from the library `{s}`. Functions are implemented by the\n//! program that provides it.\n", .{name});
        try g.w().writeAll("use lib\nuse types\n");
        if (lib.value) |own| {
            try g.w().writeAll("\n// The library's own value:\n// ");
            try g.value(own, 0);
            try g.w().writeByte('\n');
        }
        try g.members(lib, 0);
    }

    fn members(g: *Generator, lib: *const Library, depth: usize) Error!void {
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
                .library => |nested| if (nested.value) |own| {
                    try g.w().writeAll(": lib.namespace{\n");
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
                else => {
                    try g.w().writeAll(": ");
                    try g.value(member.value, depth);
                },
            }
            try g.w().writeAll(if (depth == 0) "\n" else ",\n");
        }
    }

    fn value(g: *Generator, v: Value, depth: usize) Error!void {
        const out = g.w();
        switch (v) {
            .null => try out.writeAll("null"),
            .bool => |b| try out.writeAll(if (b) "true" else "false"),
            .int => |i| try out.print("{d}", .{i}),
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
            .library => try out.writeAll("null // a library"),
            .decl_call => |call| {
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
        if (t == &schema.execution) return out.writeAll("types.Execution");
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
            .decl => |d| {
                // Without a name there is no `types` expression for it.
                try out.writeAll("types.any // ");
                for (d.options, 0..) |option, i| try out.print("{s}.{s}(...)", .{ if (i == 0) "" else " or ", option.name });
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const stdlib = @import("stdlib.zig");
const libfile = @import("libfile.zig");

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
    const lib_state: libfile.Lib = .{};
    var lib_lib = try lib_state.library(testing.allocator);
    defer lib_lib.deinit(testing.allocator);
    var message: []const u8 = "";
    const source = try a.dupeSentinel(u8, result.text, 0);
    const loaded = libfile.load(a, source, "std.sdn", &.{
        .{ .name = "types", .library = &types_lib },
        .{ .name = "lib", .library = &lib_lib },
    }, &message) catch |err| {
        std.debug.print("{s}\n{s}\n", .{ message, result.text });
        return err;
    };
    try testing.expect(loaded.get("math").?.value.library.get("pow").?.value == .function);
    try testing.expectEqual(@as(?f64, 0.01), loaded.get("units").?.value.library.get("cm").?.value.unit.factor);
    try testing.expectEqualStrings("`pow(base, exponent)`", loaded.get("math").?.value.library.get("pow").?.doc);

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
