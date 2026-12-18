//! Conversion between SDN values and JSON, ZON and SDN text.
//!
//! - `write` writes an evaluated `Value` as JSON, ZON or SDN.
//! - `parseJson`, `parseZon` read JSON/ZON into a `Value`.
//!
//! Quantities are written as `{ "value": 69, "unit": "pt" }` in JSON and
//! `.{ .value = 69, .unit = "pt" }` in ZON. Enum literals become strings in
//! JSON. A library with its own value is written as that value.
//!
//! Fields and list elements that can't be written (functions, units,
//! libraries without a value, ...) are left out and listed in the `Report`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Token = @import("Tokenizer.zig").Token;
const Ast = @import("Ast.zig");

pub const Format = enum { sdn, json, zon };

/// What a conversion left out, and why it failed if it did.
pub const Report = struct {
    arena: Allocator,
    /// Fields and list elements that were left out.
    skipped: std.ArrayList(Skipped) = .empty,
    /// Why the conversion failed, for `error.Unsupported` and `error.SyntaxError`.
    message: []const u8 = "",
    /// Where the writer currently is.
    path: std.ArrayList(Segment) = .empty,

    pub const Skipped = struct {
        /// e.g. `app.os` or `matrix[2]`
        path: []const u8,
        reason: []const u8,
    };

    const Segment = union(enum) {
        field: []const u8,
        index: usize,
    };

    fn fail(r: *Report, comptime fmt: []const u8, args: anytype) (Allocator.Error || error{Unsupported}) {
        r.message = try std.fmt.allocPrint(r.arena, fmt, args);
        return error.Unsupported;
    }

    fn skip(r: *Report, segment: Segment, reason: []const u8) Allocator.Error!void {
        var path: std.ArrayList(u8) = .empty;
        for (r.path.items) |s| try appendSegment(r.arena, &path, s);
        try appendSegment(r.arena, &path, segment);
        try r.skipped.append(r.arena, .{ .path = path.items, .reason = reason });
    }

    fn appendSegment(arena: Allocator, path: *std.ArrayList(u8), segment: Segment) Allocator.Error!void {
        switch (segment) {
            .field => |name| {
                if (path.items.len != 0) try path.append(arena, '.');
                try path.appendSlice(arena, name);
            },
            .index => |i| try path.print(arena, "[{d}]", .{i}),
        }
    }
};

pub const WriteError = Writer.Error || Allocator.Error || error{Unsupported};

/// Writes `value` as a document in `format`.
pub fn write(format: Format, value: Value, w: *Writer, report: *Report) WriteError!void {
    const root = try viewOpaques(report, value);
    // A value that only the program can compute means the output would be
    // incomplete.
    var path: std.ArrayList(Ast.PathSegment) = .empty;
    if (try findUnknown(report.arena, root, &path)) {
        var text: Writer.Allocating = .init(report.arena);
        Ast.formatPath(path.items, &text.writer) catch return error.OutOfMemory;
        return report.fail("'{s}' is only known when the program runs (a library function without `is`)", .{text.written()});
    }
    if (skipReason(format, root)) |reason| return report.fail("the document is {s}: {s}", .{ root.kindName(), reason });
    var out: Out = .{ .format = format, .w = w, .report = report };
    if (format == .sdn) {
        switch (root) {
            .object => |fields| for (try out.keptFields(fields)) |f| {
                try out.sdnField(f, 0);
                try w.writeByte('\n');
            },
            .list => {
                try out.value(root, 0);
                try w.writeByte('\n');
            },
            else => return report.fail("an SDN document must be an object or a list, found {s}", .{root.kindName()}),
        }
        return;
    }
    try out.value(root, 0);
    try w.writeByte('\n');
}

/// `value` with opaque values replaced by their value views. Opaque values
/// without one stay and are skipped later.
fn viewOpaques(report: *Report, value: Value) WriteError!Value {
    const v = value.resolved();
    switch (v) {
        .@"opaque" => |o| {
            var ctx: value_types.Context = .{ .arena = report.arena };
            const view = o.view(&ctx) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CallFailed => return report.fail("{s}", .{ctx.message orelse "the value view failed"}),
            };
            return if (view) |plain| viewOpaques(report, plain) else v;
        },
        .list => |items| {
            const out = try report.arena.alloc(Value, items.len);
            for (items, out) |item, *o| o.* = try viewOpaques(report, item);
            return .{ .list = out };
        },
        .object => |fields| {
            const out = try report.arena.dupe(Value.Field, fields);
            for (out) |*f| f.value = try viewOpaques(report, f.value);
            return .{ .object = out };
        },
        else => return v,
    }
}

/// Whether `value` contains an unknown value; `path` leads to it.
fn findUnknown(arena: Allocator, value: Value, path: *std.ArrayList(Ast.PathSegment)) Allocator.Error!bool {
    switch (value.resolved()) {
        .unknown => return true,
        .list => |items| for (items, 0..) |item, i| {
            try path.append(arena, .{ .index = i });
            if (try findUnknown(arena, item, path)) return true;
            _ = path.pop();
        },
        .object => |fields| for (fields) |f| {
            try path.append(arena, .{ .field = f.name });
            if (try findUnknown(arena, f.value, path)) return true;
            _ = path.pop();
        },
        else => {},
    }
    return false;
}

/// Why a (resolved) value can't be written in `format`, or null if it can.
fn skipReason(format: Format, value: Value) ?[]const u8 {
    return switch (value) {
        .function => "a function cannot be converted",
        .unit => "a unit cannot be converted",
        .init_call => "an init call like `.file(...)` needs a known type (a schema or sdn.eval)",
        .@"opaque" => "an opaque value without a value view cannot be converted",
        .type, .field_type => "a type cannot be converted",
        .unknown => unreachable,
        .module => "a library without its own value cannot be converted",
        .float => |f| if (std.math.isFinite(f) or format == .zon) null else switch (format) {
            .json => "JSON has no infinity or NaN",
            else => "SDN has no infinity or NaN",
        },
        .quantity => if (format == .sdn) "a quantity can't be written as SDN yet (it needs a `use` for its unit)" else null,
        .enum_literal => |name| if (format == .sdn and !canWriteName(name)) "the enum literal can't be written as an SDN name" else null,
        else => null,
    };
}

const Out = struct {
    format: Format,
    w: *Writer,
    report: *Report,

    /// The fields that can be written; the others are reported.
    fn keptFields(out: *Out, fields: []const Value.Field) Allocator.Error![]const Value.Field {
        var kept: std.ArrayList(Value.Field) = .empty;
        for (fields) |f| {
            const v = f.value.resolved();
            const bad_name: ?[]const u8 = if (out.format == .sdn and !canWriteName(f.name))
                "the name can't be written in SDN (it contains a quote or newline)"
            else
                null;
            const reason = skipReason(out.format, v) orelse bad_name;
            if (reason) |r| {
                try out.report.skip(.{ .field = f.name }, r);
            } else {
                try kept.append(out.report.arena, .{ .name = f.name, .value = v });
            }
        }
        return kept.items;
    }

    fn keptItems(out: *Out, items: []const Value) Allocator.Error![]const Value {
        var kept: std.ArrayList(Value) = .empty;
        for (items, 0..) |item, i| {
            const v = item.resolved();
            if (skipReason(out.format, v)) |reason| {
                try out.report.skip(.{ .index = i }, reason);
            } else {
                try kept.append(out.report.arena, v);
            }
        }
        return kept.items;
    }

    fn indent(out: *Out, depth: usize) Writer.Error!void {
        try out.w.splatByteAll(' ', depth * @as(usize, if (out.format == .zon) 4 else 2));
    }

    /// Writes a value that passed `skipReason`.
    fn value(out: *Out, v: Value, depth: usize) WriteError!void {
        const w = out.w;
        switch (v) {
            .null => try w.writeAll("null"),
            .bool => |b| try w.writeAll(if (b) "true" else "false"),
            .int => |i| try w.print("{d}", .{i}),
            .float => |f| {
                if (std.math.isNan(f)) return w.writeAll("nan");
                if (std.math.isInf(f)) return w.writeAll(if (f > 0) "inf" else "-inf");
                try writeFloat(w, f);
            },
            .@"union" => |u| {
                try value(out, .{
                    .object = &.{
                        .{ .name = u.name, .value = u.val.* },
                    },
                }, depth);
            },
            .string => |s| switch (out.format) {
                .json => try writeJsonString(w, s),
                .zon => try w.print("\"{f}\"", .{std.zig.fmtString(s)}),
                .sdn => try writeSdnString(w, s),
            },
            .enum_literal => |name| switch (out.format) {
                .json => try writeJsonString(w, name),
                .zon => try w.print(".{f}", .{std.zig.fmtId(name)}),
                .sdn => {
                    try w.writeByte('.');
                    try writeSdnName(w, name);
                },
            },
            .quantity => |q| {
                const number = numberValue(q.number);
                switch (out.format) {
                    .json => {
                        try w.writeAll("{ \"value\": ");
                        try out.value(number, depth);
                        try w.writeAll(", \"unit\": ");
                        try writeJsonString(w, q.unit.name);
                        try w.writeAll(" }");
                    },
                    .zon => {
                        try w.writeAll(".{ .value = ");
                        try out.value(number, depth);
                        try w.print(", .unit = \"{f}\" }}", .{std.zig.fmtString(q.unit.name)});
                    },
                    .sdn => unreachable,
                }
            },
            .list => |items| try out.writeList(items, depth),
            .object => |fields| try out.writeObject(fields, depth),
            .function, .module, .unit, .init_call, .@"opaque", .type, .field_type, .unknown => unreachable,
        }
    }

    fn writeList(out: *Out, all_items: []const Value, depth: usize) WriteError!void {
        const w = out.w;
        const items = try out.keptItems(all_items);
        const open, const close = switch (out.format) {
            .json, .sdn => .{ "[", "]" },
            .zon => .{ ".{", "}" },
        };
        if (items.len == 0) return w.print("{s}{s}", .{ open, close });

        // Short SDN lists of plain values stay on one line.
        if (out.format == .sdn and items.len <= 8 and for (items) |item| {
            if (item == .list or item == .object or item == .string) break false;
        } else true) {
            try w.writeAll("[ ");
            for (items, 0..) |item, i| {
                if (i != 0) try w.writeAll(", ");
                try out.value(item, depth);
            }
            return w.writeAll(" ]");
        }

        try w.print("{s}\n", .{open});
        for (items, 0..) |item, i| {
            try out.indent(depth + 1);
            try out.report.path.append(out.report.arena, .{ .index = i });
            try out.value(item, depth + 1);
            _ = out.report.path.pop();
            // JSON has no trailing comma.
            try w.writeAll(if (out.format != .json or i + 1 < items.len) ",\n" else "\n");
        }
        try out.indent(depth);
        try w.writeAll(close);
    }

    fn writeObject(out: *Out, all_fields: []const Value.Field, depth: usize) WriteError!void {
        const w = out.w;
        const fields = try out.keptFields(all_fields);
        if (fields.len == 0) return w.writeAll(switch (out.format) {
            .json, .sdn => "{}",
            .zon => ".{}",
        });

        try w.writeAll(if (out.format == .zon) ".{\n" else "{\n");
        for (fields, 0..) |f, i| {
            switch (out.format) {
                .json => {
                    try out.indent(depth + 1);
                    try writeJsonString(w, f.name);
                    try w.writeAll(": ");
                    try out.fieldValue(f, depth + 1);
                },
                .zon => {
                    try out.indent(depth + 1);
                    try w.print(".{f} = ", .{std.zig.fmtId(f.name)});
                    try out.fieldValue(f, depth + 1);
                },
                .sdn => try out.sdnField(f, depth + 1),
            }
            try w.writeAll(if (out.format != .json or i + 1 < fields.len) ",\n" else "\n");
        }
        try out.indent(depth);
        try w.writeByte('}');
    }

    fn fieldValue(out: *Out, f: Value.Field, depth: usize) WriteError!void {
        try out.report.path.append(out.report.arena, .{ .field = f.name });
        try out.value(f.value, depth);
        _ = out.report.path.pop();
    }

    fn sdnField(out: *Out, f: Value.Field, depth: usize) WriteError!void {
        try out.indent(depth);
        try writeSdnName(out.w, f.name);
        // Objects use the `name{ ... }` shorthand.
        if (f.value != .object) try out.w.writeAll(": ");
        try out.fieldValue(f, depth);
    }
};

// ---------------------------------------------------------------------------
// Text helpers

fn writeJsonString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

pub fn writeSdnString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '$' => try w.writeAll("\\$"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\x{x:0>2}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// Writes a name as is, or as `@"..."` if it isn't a plain SDN name.
pub fn writeSdnName(w: *Writer, name: []const u8) Writer.Error!void {
    if (isPlainName(name)) return w.writeAll(name);
    try w.print("@\"{s}\"", .{name});
}

/// Whether `name` is a plain SDN identifier (not a keyword).
pub fn isPlainName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return Token.getKeyword(name) == null;
}

/// Whether `name` can be written in SDN at all, plain or as `@"..."`.
pub fn canWriteName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (c == '"' or c == '\n' or c == '\r') return false;
    return true;
}

/// Writes a float so it reads back as a float (`1.0`, not `1`).
pub fn writeFloat(w: *Writer, f: f64) Writer.Error!void {
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{f}) catch unreachable;
    try w.writeAll(text);
    if (std.mem.indexOfAny(u8, text, ".eE") == null) try w.writeAll(".0");
}

fn numberValue(n: Value.Number) Value {
    return switch (n) {
        .int => |i| .{ .int = i },
        .float => |f| .{ .float = f },
    };
}

// ---------------------------------------------------------------------------
// Reading JSON and ZON

pub const ParseError = Allocator.Error || error{ Unsupported, SyntaxError };

/// Parses JSON into a value, allocated in `report.arena`.
pub fn parseJson(source: []const u8, report: *Report) ParseError!Value {
    const json = std.json.parseFromSliceLeaky(std.json.Value, report.arena, source, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            report.message = try std.fmt.allocPrint(report.arena, "invalid JSON: {t}", .{err});
            return error.SyntaxError;
        },
    };
    return fromJson(json, report);
}

fn fromJson(json: std.json.Value, report: *Report) (Allocator.Error || error{Unsupported})!Value {
    return switch (json) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .number_string => |s| report.fail("the number {s} does not fit into 64 bits", .{s}),
        .string => |s| .{ .string = s },
        .array => |array| blk: {
            const items = try report.arena.alloc(Value, array.items.len);
            for (array.items, items) |item, *v| v.* = try fromJson(item, report);
            break :blk .{ .list = items };
        },
        .object => |object| blk: {
            const fields = try report.arena.alloc(Value.Field, object.count());
            for (object.keys(), object.values(), fields) |name, item, *f| {
                f.* = .{ .name = name, .value = try fromJson(item, report) };
            }
            break :blk .{ .object = fields };
        },
    };
}

/// Parses ZON into a value, allocated in `report.arena`. `.{}` becomes an
/// empty object, since without a schema it can't be told apart from an
/// empty list.
pub fn parseZon(source: [:0]const u8, report: *Report) ParseError!Value {
    const arena = report.arena;
    const tree = try std.zig.Ast.parse(arena, source, .{ .mode = .zon });
    if (tree.errors.len != 0) {
        const loc = tree.tokenLocation(0, tree.errors[0].token);
        report.message = try std.fmt.allocPrint(arena, "invalid ZON at line {d}, column {d}", .{ loc.line + 1, loc.column + 1 });
        return error.SyntaxError;
    }
    const zoir = try std.zig.ZonGen.generate(arena, tree, .{});
    if (zoir.hasCompileErrors()) {
        report.message = try std.fmt.allocPrint(arena, "invalid ZON: {s}", .{zoir.compile_errors[0].msg.get(&zoir)});
        return error.SyntaxError;
    }
    return fromZoir(&zoir, .root, report);
}

fn fromZoir(zoir: *const std.zig.Zoir, index: std.zig.Zoir.Node.Index, report: *Report) (Allocator.Error || error{Unsupported})!Value {
    return switch (index.get(zoir)) {
        .true => .{ .bool = true },
        .false => .{ .bool = false },
        .null => .null,
        .pos_inf => .{ .float = std.math.inf(f64) },
        .neg_inf => .{ .float = -std.math.inf(f64) },
        .nan => .{ .float = std.math.nan(f64) },
        .int_literal => |int| switch (int) {
            .small => |i| .{ .int = i },
            .big => |big| .{ .int = big.toInt(i64) catch return report.fail("an integer does not fit into 64 bits", .{}) },
        },
        .float_literal => |f| .{ .float = @floatCast(f) },
        .char_literal => |c| .{ .int = c },
        .enum_literal => |name| .{ .enum_literal = name.get(zoir) },
        .string_literal => |s| .{ .string = s },
        .empty_literal => .{ .object = &.{} },
        .array_literal => |range| blk: {
            const items = try report.arena.alloc(Value, range.len);
            for (items, 0..) |*v, i| v.* = try fromZoir(zoir, range.at(@intCast(i)), report);
            break :blk .{ .list = items };
        },
        .struct_literal => |s| blk: {
            const fields = try report.arena.alloc(Value.Field, s.names.len);
            for (fields, s.names, 0..) |*f, name, i| {
                f.* = .{ .name = name.get(zoir), .value = try fromZoir(zoir, s.vals.at(@intCast(i)), report) };
            }
            break :blk .{ .object = fields };
        },
    };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const Module = @import("Module.zig");

fn expectWrite(format: Format, value: Value, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var report: Report = .{ .arena = arena.allocator() };
    try write(format, value, &out.writer, &report);
    try testing.expectEqualStrings(expected, out.written());
}

const pt: @import("Value.zig").Unit = .{ .name = "pt", .dimension = "length" };

const sample: Value = .{ .object = &.{
    .{ .name = "name", .value = .{ .string = "a \"b\" $c" } },
    .{ .name = "size", .value = .{ .quantity = .{ .number = .{ .int = 12 }, .unit = &pt } } },
    .{ .name = "ratio", .value = .{ .float = 1 } },
    .{ .name = "os", .value = .{ .enum_literal = "linux" } },
    .{ .name = "list", .value = .{ .list = &.{ .{ .int = 1 }, .null } } },
    .{ .name = "empty", .value = .{ .object = &.{} } },
} };

test "write JSON" {
    try expectWrite(.json, sample,
        \\{
        \\  "name": "a \"b\" $c",
        \\  "size": { "value": 12, "unit": "pt" },
        \\  "ratio": 1.0,
        \\  "os": "linux",
        \\  "list": [
        \\    1,
        \\    null
        \\  ],
        \\  "empty": {}
        \\}
        \\
    );
}

test "write ZON" {
    try expectWrite(.zon, sample,
        \\.{
        \\    .name = "a \"b\" $c",
        \\    .size = .{ .value = 12, .unit = "pt" },
        \\    .ratio = 1.0,
        \\    .os = .linux,
        \\    .list = .{
        \\        1,
        \\        null,
        \\    },
        \\    .empty = .{},
        \\}
        \\
    );
}

test "JSON to SDN" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var report: Report = .{ .arena = arena.allocator() };
    const value = try parseJson(
        \\{ "name": "price: $5", "content-type": "text", "if": true, "nested": { "list": [1, 2.5, true], "objects": [{ "a": 1 }] } }
    , &report);
    try expectWrite(.sdn, value,
        \\name: "price: \$5"
        \\@"content-type": "text"
        \\@"if": true
        \\nested{
        \\  list: [ 1, 2.5, true ],
        \\  objects: [
        \\    {
        \\      a: 1,
        \\    },
        \\  ],
        \\}
        \\
    );
    try testing.expectError(error.SyntaxError, parseJson("{", &report));
}

test "ZON to SDN" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var report: Report = .{ .arena = arena.allocator() };
    const value = try parseZon(
        \\.{ .name = "x", .os = .linux, .@"a b" = .@"c d", .char = 'A', .none = .{} }
    , &report);
    try expectWrite(.sdn, value,
        \\name: "x"
        \\os: .linux
        \\@"a b": .@"c d"
        \\char: 65
        \\none{}
        \\
    );
    try testing.expectError(error.SyntaxError, parseZon(".{ .a = }", &report));
}

test "values that can't be converted are left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var report: Report = .{ .arena = arena.allocator() };

    const empty_lib: Module = .{};
    const named_lib: Module = .{ .value = .{ .string = "linux" } };
    const value: Value = .{ .object = &.{
        .{ .name = "a", .value = .{ .int = 1 } },
        .{ .name = "u", .value = .{ .unit = &pt } },
        .{ .name = "nested", .value = .{ .object = &.{
            .{ .name = "lib", .value = .{ .module = &empty_lib } },
            .{ .name = "os", .value = .{ .module = &named_lib } },
        } } },
        .{ .name = "list", .value = .{ .list = &.{ .{ .int = 1 }, .{ .unit = &pt } } } },
        .{ .name = "q\"uote", .value = .{ .int = 2 } },
    } };
    try write(.json, value, &out.writer, &report);
    try testing.expectEqualStrings(
        \\{
        \\  "a": 1,
        \\  "nested": {
        \\    "os": "linux"
        \\  },
        \\  "list": [
        \\    1
        \\  ],
        \\  "q\"uote": 2
        \\}
        \\
    , out.written());
    try testing.expectEqual(@as(usize, 3), report.skipped.items.len);
    try testing.expectEqualStrings("u", report.skipped.items[0].path);
    try testing.expectEqualStrings("nested.lib", report.skipped.items[1].path);
    try testing.expectEqualStrings("list[1]", report.skipped.items[2].path);

    // SDN can't write names with quotes.
    report.skipped.clearRetainingCapacity();
    out.clearRetainingCapacity();
    try write(.sdn, value, &out.writer, &report);
    for (report.skipped.items) |skipped| {
        if (std.mem.eql(u8, skipped.path, "q\"uote")) break;
    } else return error.TestExpectedSkip;

    // The document itself must be convertible.
    try testing.expectError(error.Unsupported, write(.sdn, .{ .int = 1 }, &out.writer, &report));
    try testing.expectError(error.Unsupported, write(.json, .{ .unit = &pt }, &out.writer, &report));
}
