//! Types for tests: a host library with an opaque type.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Module = @import("Module.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;

/// A host library with an opaque type `Path`, for the tests.
pub const Path = struct {
    pub const Data = struct {
        dir: []const u8,
        name: []const u8,

        pub const sdn_type = &path_type;
        pub fn fromOpaque(o: *const value_types.Opaque) Data {
            return dataOf(o).*;
        }
    };

    const view_type: value_types.Type = .@"struct"("", &.{
        .{ .name = "dir", .type = &.string },
        .{ .name = "name", .type = &.string },
    });
    pub const path_type: value_types.Type = .@"opaque"(
        "Path",
        "A path.",
        &.{.{ .name = "file", .value = .{ .function = &file_fn }, .doc = "A file path." }},
        .{
            .methods = &.{.{ .name = "join", .value = .{ .function = &join_fn } }},
            .value_type = &view_type,
            .coercions = &.{
                .to(&view_type, view),
                .to(&.string, format),
            },
        },
    );
    const file_fn: value_types.Function = .{ .call = file, .params = &.{&.string}, .returns = &path_type };
    const join_fn: value_types.Function = .{ .call = join, .params = &.{ &path_type, &.string }, .returns = &path_type };
    const open_fn: value_types.Function = .{ .call = open, .params = &.{&path_type}, .returns = &.string };
    const later_fn: value_types.Function = .{ .call = later, .params = &.{}, .returns = &path_type };
    /// A string or a Path, chosen by the value.
    pub const arg_type: value_types.Type = .implicitUnion("", &.{
        .{ .name = "text", .type = &.string },
        .{ .name = "path", .type = &path_type },
    });
    /// `cat("a", .file("x/b"), ...)`: the texts and file names, space separated.
    const cat_fn: value_types.Function = .{ .call = cat, .params = &.{}, .rest = &arg_type, .returns = &.string };

    /// `arg_type` in Zig.
    const Arg = union(enum) {
        text: []const u8,
        path: Data,
        pub const sdn_explicit = false;
    };

    fn cat(ctx: *value_types.Context, args: []const Value) value_types.Error!Value {
        var w: std.Io.Writer.Allocating = .init(ctx.arena);
        for (args, 0..) |arg, i| {
            const text = switch (try ctx.expectUnion(Arg, arg)) {
                .text => |s| s,
                .path => |data| data.name,
            };
            w.writer.print("{s}{s}", .{ if (i == 0) "" else " ", text }) catch return error.OutOfMemory;
        }
        return .{ .string = w.written() };
    }

    fn make(ctx: *value_types.Context, dir: []const u8, name: []const u8) value_types.Error!Value {
        return .{ .@"opaque" = try ctx.makeOpaque(Data, .{ .dir = dir, .name = name }) };
    }

    fn dataOf(o: *const value_types.Opaque) *const Data {
        return @ptrCast(@alignCast(o.userdata.?));
    }

    fn file(ctx: *value_types.Context, args: []const Value) value_types.Error!Value {
        const text = try ctx.expectSingleArg([]const u8, args);
        const slash = std.mem.lastIndexOfScalar(u8, text, '/') orelse return make(ctx, "", text);
        return make(ctx, text[0..slash], text[slash + 1 ..]);
    }

    fn join(ctx: *value_types.Context, args: []const Value) value_types.Error!Value {
        const data = dataOf(args[0].@"opaque");
        return make(ctx, try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ data.dir, data.name }), try ctx.expectString(args[1]));
    }

    fn open(ctx: *value_types.Context, args: []const Value) value_types.Error!Value {
        const val = try ctx.expectSingleArgValue(args);
        if (val != .@"opaque") return ctx.fail("expected a Path, found {s}", .{val.kindName()});
        return try format(ctx, val);
    }

    fn later(_: *value_types.Context, _: []const Value) value_types.Error!Value {
        return .{ .unknown = &path_type };
    }

    fn view(ctx: *value_types.Context, val: Value) value_types.Error!Value {
        const data = dataOf(val.@"opaque");
        const fields = try ctx.arena.alloc(Value.Field, 2);
        fields[0] = .{ .name = "dir", .value = .{ .string = data.dir } };
        fields[1] = .{ .name = "name", .value = .{ .string = data.name } };
        return .{ .object = fields };
    }

    fn format(ctx: *value_types.Context, val: Value) value_types.Error!Value {
        const data = dataOf(val.@"opaque");
        const s = try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ data.dir, data.name });
        return .{ .string = s };
    }

    pub fn module(gpa: Allocator) !Module {
        var host: Module = .{};
        try host.put(gpa, "Path", .{ .type = &path_type }, path_type.doc);
        try host.put(gpa, "open", .{ .function = &open_fn }, "");
        try host.put(gpa, "later", .{ .function = &later_fn }, "");
        try host.put(gpa, "cat", .{ .function = &cat_fn }, "");
        return host;
    }
};
