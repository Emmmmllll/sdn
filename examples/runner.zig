//! An example runner: a program that reads SDN documents with its own
//! schema (from a Zig type) and library (with an opaque type), and
//! describes both for the language server.
//!
//!     zig build example-runner
//!     zig-out/bin/example-runner greeting.sdn
//!     zig-out/bin/example-runner --sdn-describe /tmp/description
//!
//! The editor names it in the language server's `initializationOptions`:
//! `{ runners: [ { command: ["zig-out/bin/example-runner"], documents: ["**/greeting.sdn"] } ] }`.
//!
//! A document:
//!
//!     use fs
//!     name: "World"
//!     out: .file("out/hello.txt")
//!     greeting: "Hi from $out.dir"

const std = @import("std");
const sdn = @import("sdn");

/// A file path. Documents create it with `.file("a/b.txt")`, call
/// `p.join("c")`, read `p.dir` / `p.name` and write it as `"$p"`.
const Path = struct {
    text: []const u8,

    pub const sdn_type = &path_type;

    pub fn fromOpaque(o: *const sdn.Opaque) Path {
        return dataOf(o).*;
    }
};

const view_type: sdn.Type = .@"struct"("", &.{
    .{ .name = "dir", .type = &.string, .doc = "The directory." },
    .{ .name = "name", .type = &.string, .doc = "The file name." },
});

const path_type: sdn.Type = .@"opaque"(
    "Path",
    "A file path.",
    &.{.{ .name = "file", .value = .{ .function = &file_fn }, .doc = "`.file(\"a/b.txt\")`: a file path." }},
    .{
        .methods = &.{.{ .name = "join", .value = .{ .function = &join_fn }, .doc = "`p.join(\"c\")`: a path below this one." }},
        .value = view,
        .value_type = &view_type,
        .format = format,
    },
);

const file_fn: sdn.Function = .{ .call = file, .params = &.{&.string}, .returns = &path_type };
const join_fn: sdn.Function = .{ .call = join, .params = &.{ &path_type, &.string }, .returns = &path_type };

fn dataOf(o: *const sdn.Opaque) *const Path {
    return @ptrCast(@alignCast(o.userdata.?));
}

fn make(ctx: *sdn.CallContext, text: []const u8) sdn.CallError!sdn.Value {
    const path = try ctx.arena.create(Path);
    path.* = .{ .text = text };
    const o = try ctx.arena.create(sdn.Opaque);
    o.* = .{ .type = &path_type, .userdata = path };
    return .{ .@"opaque" = o };
}

fn file(ctx: *sdn.CallContext, args: []const sdn.Value) sdn.CallError!sdn.Value {
    return make(ctx, try ctx.expectSingleArg([]const u8, args));
}

fn join(ctx: *sdn.CallContext, args: []const sdn.Value) sdn.CallError!sdn.Value {
    const base = dataOf(args[0].@"opaque");
    return make(ctx, try std.fs.path.join(ctx.arena, &.{ base.text, try ctx.expectString(args[1]) }));
}

fn view(ctx: *sdn.CallContext, self: *const sdn.Opaque) sdn.CallError!sdn.Value {
    const text = dataOf(self).text;
    const fields = try ctx.arena.alloc(sdn.Value.Field, 2);
    fields[0] = .{ .name = "dir", .value = .{ .string = std.fs.path.dirname(text) orelse "." } };
    fields[1] = .{ .name = "name", .value = .{ .string = std.fs.path.basename(text) } };
    return .{ .object = fields };
}

fn format(_: *sdn.CallContext, self: *const sdn.Opaque) sdn.CallError![]const u8 {
    return dataOf(self).text;
}

/// What the program reads.
const Config = struct {
    name: []const u8,
    greeting: []const u8 = "Hello",
    out: ?Path = null,

    pub const sdn_docs = .{
        .name = "Who to greet.",
        .greeting = "How to greet.",
        .out = "Where to write the greeting; stdout without it.",
    };
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var fs_lib: sdn.Module = .{ .doc = "Files." };
    defer fs_lib.deinit(gpa);
    try fs_lib.put(gpa, "Path", .{ .type = &path_type }, path_type.doc);
    const libraries: []const sdn.Module.Named = &.{.{ .name = "fs", .module = &fs_lib }};

    // `--sdn-describe <dir>`: for the language server.
    if (try sdn.runner.handleArgs(gpa, io, args[1..], .{
        .schema = sdn.schemaOf(Config),
        .libraries = libraries,
    })) return;

    if (args.len != 2) {
        std.debug.print("usage: example-runner <file.sdn> | --sdn-describe <dir>\n", .{});
        std.process.exit(2);
    }
    const source = try std.Io.Dir.cwd().readFileAllocOptions(io, args[1], gpa, .unlimited, .of(u8), 0);
    defer gpa.free(source);
    var diagnostics: sdn.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    const parsed = sdn.eval(Config, gpa, source, .{ .libraries = libraries, .diagnostics = &diagnostics }) catch |err| {
        for (diagnostics.messages.items) |m| std.debug.print("{s}\n", .{m.text});
        return err;
    };
    defer parsed.deinit();
    const c = parsed.value;
    std.debug.print("{s}, {s}! (to {s})\n", .{ c.greeting, c.name, if (c.out) |p| p.text else "stdout" });
}
