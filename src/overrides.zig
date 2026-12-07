//! A set of named libraries that can be adjusted from outside the program,
//! e.g. from command-line arguments:
//!
//!     --set std.os.theme='"dark"'        a fixed value (an SDN expression)
//!     --cmd tools.git='git'              a function that runs a command
//!
//! A value computed once by a command doesn't need `--cmd`; the shell does
//! that: `--set build.hash="\"$(git rev-parse HEAD)\""`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Sema = @import("Sema.zig");
const Eval = @import("Eval.zig");
const convert = @import("convert.zig");
const Library = @import("Library.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;

/// Top-level libraries by name. Owns everything added through it.
pub const Libraries = struct {
    root: Library = .{},

    pub fn deinit(libs: *Libraries, gpa: Allocator) void {
        libs.root.deinit(gpa);
    }

    /// Adds an empty top-level library, or replaces one.
    pub fn add(libs: *Libraries, gpa: Allocator, name: []const u8, doc: []const u8) Allocator.Error!*Library {
        return libs.root.addNamespace(gpa, name, doc);
    }

    /// The libraries in the form `Sema` and `Eval` take.
    pub fn named(libs: *const Libraries, arena: Allocator) Allocator.Error![]const Library.Named {
        var result: std.ArrayList(Library.Named) = .empty;
        for (libs.root.members.keys(), libs.root.members.values()) |name, member| {
            if (member.value == .library) try result.append(arena, .{ .name = name, .library = member.value.library });
        }
        return result.items;
    }

    pub const PathError = Allocator.Error || error{InvalidPath};

    /// The library that holds the last name of `path` (`std.os` for
    /// `std.os.theme`). Missing libraries are created; a plain value on the
    /// way becomes a library with that value as its own value.
    fn parentOf(libs: *Libraries, gpa: Allocator, path: []const u8) PathError!struct { *Library, []const u8 } {
        var lib = &libs.root;
        var it = std.mem.splitScalar(u8, path, '.');
        var name = it.first();
        while (it.next()) |next| {
            if (name.len == 0) return error.InvalidPath;
            lib = try lib.namespace(gpa, name) orelse return error.InvalidPath;
            name = next;
        }
        if (name.len == 0) return error.InvalidPath;
        return .{ lib, name };
    }

    /// Sets the member at `path`. If it is a library (namespace), its own
    /// value is set and its members stay. Top-level names are always
    /// libraries, since documents can only `use` libraries.
    fn set(libs: *Libraries, gpa: Allocator, path: []const u8, value: Value, doc: []const u8) PathError!void {
        const lib, const name = try libs.parentOf(gpa, path);
        if (lib == &libs.root or lib.getLibrary(name) != null) {
            const nested = try lib.namespace(gpa, name) orelse return error.InvalidPath;
            nested.setValue(gpa, value);
            return;
        }
        try lib.put(gpa, name, value, doc);
    }

    /// Sets the member at `path` to a fixed value. The value must outlive
    /// the libraries.
    pub fn setValue(libs: *Libraries, gpa: Allocator, path: []const u8, value: Value) PathError!void {
        try libs.set(gpa, path, value, "Set from outside the document.");
    }

    /// Makes the member at `path` a function that runs `command`. The
    /// command must outlive the libraries.
    pub fn setCommand(libs: *Libraries, gpa: Allocator, path: []const u8, command: *Command) PathError!void {
        command.function = .{ .call = runCommand, .userdata = command };
        try libs.set(gpa, path, .{ .function = &command.function }, command.command);
    }
};

/// A shell command used as a function. Its arguments are passed to the
/// command (lists and objects as JSON), and its standard output (without
/// the trailing newline) is the result, as a string.
pub const Command = struct {
    command: []const u8,
    io: std.Io,
    /// Set by `Libraries.setCommand`.
    function: value_types.Function = undefined,
};

fn runCommand(ctx: *value_types.Context, args: []const Value) value_types.Error!Value {
    const command: *const Command = @ptrCast(@alignCast(ctx.userdata.?));
    if (builtin.os.tag == .windows) return ctx.fail("commands are not supported on Windows yet", .{});

    var argv: std.ArrayList([]const u8) = .empty;
    // `sh -c 'cmd "$@"' sdn args...` passes the arguments without quoting issues.
    try argv.appendSlice(ctx.arena, &.{ "/bin/sh", "-c", try std.fmt.allocPrint(ctx.arena, "{s} \"$@\"", .{command.command}), "sdn" });
    for (args) |arg| {
        try argv.append(ctx.arena, switch (arg) {
            .string => |s| s,
            .int, .float, .bool, .enum_literal, .quantity => try std.fmt.allocPrint(ctx.arena, "{f}", .{Eval.fmtScalar(arg)}),
            .null => "null",
            .list, .object => blk: {
                var json: std.Io.Writer.Allocating = .init(ctx.arena);
                var report: convert.Report = .{ .arena = ctx.arena };
                convert.write(.json, arg, &json.writer, &report) catch |err| switch (err) {
                    error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
                    error.Unsupported => return ctx.fail("cannot pass to a command: {s}", .{report.message}),
                };
                break :blk std.mem.trimEnd(u8, json.written(), "\n");
            },
            else => return ctx.fail("{s} cannot be passed to a command", .{arg.kindName()}),
        });
    }

    const result = std.process.run(ctx.arena, command.io, .{ .argv = argv.items }) catch |err|
        return ctx.fail("cannot run '{s}': {t}", .{ command.command, err });
    if (!result.term.success()) {
        const stderr = std.mem.trim(u8, result.stderr, " \r\n");
        return ctx.fail("'{s}' failed: {s}", .{ command.command, stderr });
    }
    return .{ .string = std.mem.trimEnd(u8, result.stdout, "\r\n") };
}

pub const ParseValueError = Allocator.Error || error{InvalidValue};

/// Evaluates an SDN expression without libraries, e.g. `"dark"`, `12`,
/// `[1, 2]` or `{ a: 1 }`. Everything is allocated in `arena`.
pub fn parseValue(arena: Allocator, source: []const u8) ParseValueError!Value {
    const document = try std.fmt.allocPrintSentinel(arena, "v: {s}", .{source}, 0);
    const tree = try arena.create(Ast);
    tree.* = try Ast.parse(arena, document);
    if (tree.errors.len != 0) return error.InvalidValue;
    const sema = try Sema.analyze(arena, tree, .{});
    if (sema.errors.len != 0) return error.InvalidValue;
    const result = try Eval.evaluate(arena, tree, &sema, .{});
    if (result.errors.len != 0) return error.InvalidValue;
    const fields = result.value.object;
    if (fields.len != 1) return error.InvalidValue;
    return fields[0].value;
}

test "set values and commands" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var libs: Libraries = .{};
    defer libs.deinit(gpa);
    const std_lib = try libs.add(gpa, "std", "");
    _ = try std_lib.addNamespace(gpa, "os", "");

    try libs.setValue(gpa, "std.os.theme", try parseValue(arena.allocator(), "\"dark\""));
    try libs.setValue(gpa, "host.build.number", try parseValue(arena.allocator(), "40 + 2"));
    try std.testing.expectEqualStrings("dark", std_lib.getLibrary("os").?.get("theme").?.value.string);
    try std.testing.expectEqual(@as(i64, 42), libs.root.getLibrary("host").?.getLibrary("build").?.get("number").?.value.int);

    try std.testing.expectError(error.InvalidPath, libs.setValue(gpa, "std..x", .null));
    // A top-level name is a library with its own value.
    try libs.setValue(gpa, "version", .{ .int = 3 });
    try std.testing.expectEqual(@as(i64, 3), libs.root.getLibrary("version").?.value.?.int);
    // Setting a namespace sets its own value and keeps its members.
    try libs.setValue(gpa, "std.os", .{ .string = "linux" });
    try std.testing.expectEqualStrings("linux", std_lib.getLibrary("os").?.value.?.string);
    try std.testing.expect(std_lib.getLibrary("os").?.get("theme") != null);
    // A path through a value turns the value into a namespace.
    try libs.setValue(gpa, "std.os.theme.contrast", .{ .string = "high" });
    const theme = std_lib.getLibrary("os").?.getLibrary("theme").?;
    try std.testing.expectEqualStrings("dark", theme.value.?.string);
    try std.testing.expectEqualStrings("high", theme.get("contrast").?.value.string);
    try std.testing.expectError(error.InvalidValue, parseValue(arena.allocator(), "1 +"));
    try std.testing.expectError(error.InvalidValue, parseValue(arena.allocator(), "unknown"));

    const named = try libs.named(arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), named.len);
}
