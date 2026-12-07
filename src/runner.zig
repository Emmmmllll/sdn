//! Runners: programs that read SDN documents with their own schema and
//! libraries. A runner describes them as SDN files, so the language server
//! can check and complete its documents without linking to it:
//!
//!     my-app --sdn-describe <dir>
//!
//! writes
//!
//!     <dir>/description.sdn          what is there, in load order
//!     <dir>/schema.sdn               the schema (if any)
//!     <dir>/libraries/<name>.sdn     one library file per library
//!
//! Functions are written without `is`: in the editor their results are
//! values of the declared type that are only known when the program runs.
//! A Zig runner does it with one call at the start of `main`:
//!
//!     if (try sdn.runner.handleArgs(gpa, io, args, .{
//!         .schema = sdn.schemaOf(Config),
//!         .libraries = &.{.{ .name = "pkg", .module = &pkg_lib }},
//!     })) return;

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Module = @import("Module.zig");
const Type = @import("Value.zig").Type;
const libgen = @import("libgen.zig");
const typed = @import("typed.zig");

pub const Description = struct {
    /// The schema documents are read with.
    schema: ?*const Type = null,
    /// The libraries documents can `use`. A library may use the types of
    /// the libraries before it.
    libraries: []const Module.Named = &.{},
};

/// `description.sdn`: the index the language server reads.
pub const Index = struct {
    /// Relative to the description's directory.
    schema: ?[]const u8 = null,
    libraries: []const Library = &.{},

    pub const Library = struct {
        name: []const u8,
        file: []const u8,
    };
};

/// The option runners accept: `--sdn-describe <dir>`.
pub const describe_option = "--sdn-describe";

/// Writes the description into `dir` (created if missing).
pub fn describe(gpa: Allocator, io: Io, dir_path: []const u8, description: Description) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dir_path);
    var dir = try cwd.openDir(io, dir_path, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "libraries");

    var index: std.Io.Writer.Allocating = .init(arena);
    const w = &index.writer;
    try w.writeAll("//! Written by `--sdn-describe`; read by the SDN language server.\n");
    if (description.schema) |schema| {
        const text = try libgen.generateSchema(arena, schema, description.libraries);
        try dir.writeFile(io, .{ .sub_path = "schema.sdn", .data = text });
        try w.writeAll("schema: \"schema.sdn\"\n");
    }
    try w.writeAll("libraries: [\n");
    for (description.libraries, 0..) |library, i| {
        // Types of the libraries before this one are referenced by path.
        const result = try libgen.generateWith(arena, library.name, library.module, description.libraries[0..i]);
        const file = try std.fmt.allocPrint(arena, "libraries/{s}.sdn", .{library.name});
        try dir.writeFile(io, .{ .sub_path = file, .data = result.text });
        try w.print("  {{ name: \"{s}\", file: \"{s}\" }},\n", .{ library.name, file });
    }
    try w.writeAll("]\n");
    try dir.writeFile(io, .{ .sub_path = "description.sdn", .data = index.written() });
}

/// Handles `--sdn-describe <dir>` in `args` (without the program name).
/// Returns true if it did; the runner should exit then.
pub fn handleArgs(gpa: Allocator, io: Io, args: []const []const u8, description: Description) !bool {
    for (args, 0..) |arg, i| {
        if (!std.mem.eql(u8, arg, describe_option)) continue;
        if (i + 1 >= args.len) return error.MissingDescribeDirectory;
        try describe(gpa, io, args[i + 1], description);
        return true;
    }
    return false;
}

/// Reads `description.sdn` from `dir`.
pub fn readIndex(gpa: Allocator, io: Io, dir_path: []const u8) !typed.Parsed(Index) {
    const path = try std.fs.path.join(gpa, &.{ dir_path, "description.sdn" });
    defer gpa.free(path);
    const source = try Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .unlimited, .of(u8), 0);
    defer gpa.free(source);
    return typed.eval(Index, gpa, source, .{ .add_std = false });
}

pub const Loaded = struct {
    libraries: []const Module.Named,
    schema: ?*const Type,
    /// The files read (for watching).
    files: []const []const u8,
};

/// Loads a description written by `describe`: the libraries in order (each
/// sees `std` from `base`, `types`, `lib` and the ones before it), then the
/// schema (it sees `base`, `types` and the libraries). Everything is
/// allocated in `arena`. `message` says what failed.
pub fn load(arena: Allocator, io: Io, dir_path: []const u8, base: []const Module.Named, message: *[]const u8) !Loaded {
    const schema = @import("schema.zig");
    const libfile = @import("libfile.zig");
    var index = try readIndex(arena, io, dir_path);
    _ = &index;
    const types_lib = try arena.create(Module);
    types_lib.* = try schema.createTypesLibrary(arena);
    const lib_lib = try arena.create(Module);
    lib_lib.* = try libfile.createLibLibrary(arena);

    var files: std.ArrayList([]const u8) = .empty;
    var described: std.ArrayList(Module.Named) = .empty;
    for (index.value.libraries) |library| {
        const path = try std.fs.path.join(arena, &.{ dir_path, library.file });
        try files.append(arena, path);
        const source = try Io.Dir.cwd().readFileAllocOptions(io, path, arena, .unlimited, .of(u8), 0);
        var visible: std.ArrayList(Module.Named) = .empty;
        try visible.appendSlice(arena, base);
        try visible.appendSlice(arena, &.{ .{ .name = "types", .module = types_lib }, .{ .name = "lib", .module = lib_lib } });
        try visible.appendSlice(arena, described.items);
        const module = try libfile.load(arena, source, path, visible.items, message);
        try described.append(arena, .{ .name = try arena.dupe(u8, library.name), .module = module });
    }
    var schema_type: ?*const Type = null;
    if (index.value.schema) |file| {
        const path = try std.fs.path.join(arena, &.{ dir_path, file });
        try files.append(arena, path);
        const source = try Io.Dir.cwd().readFileAllocOptions(io, path, arena, .unlimited, .of(u8), 0);
        var visible: std.ArrayList(Module.Named) = .empty;
        try visible.appendSlice(arena, base);
        try visible.append(arena, .{ .name = "types", .module = types_lib });
        try visible.appendSlice(arena, described.items);
        schema_type = try schema.load(arena, source, path, visible.items, message);
    }
    return .{ .libraries = described.items, .schema = schema_type, .files = files.items };
}

/// Whether `path` matches the glob `pattern`: `*` is any text without
/// `/`, `**` any text, `?` one character. A relative pattern may match at
/// any directory of an absolute path (`config/*.sdn` matches
/// `/home/me/app/config/a.sdn`).
pub fn matchesPath(pattern: []const u8, path: []const u8) bool {
    if (std.fs.path.isAbsolute(pattern)) return globMatch(pattern, path);
    for (0..path.len) |i| {
        if (i != 0 and path[i - 1] != '/') continue;
        if (globMatch(pattern, path[i..])) return true;
    }
    return false;
}

pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return text.len == 0;
    if (std.mem.startsWith(u8, pattern, "**")) {
        // `**/` also matches no directory at all.
        const rest = pattern[2..];
        if (std.mem.startsWith(u8, rest, "/") and globMatch(rest[1..], text)) return true;
        for (0..text.len + 1) |i| if (globMatch(rest, text[i..])) return true;
        return false;
    }
    switch (pattern[0]) {
        '*' => {
            for (0..text.len + 1) |i| {
                if (globMatch(pattern[1..], text[i..])) return true;
                if (i < text.len and text[i] == '/') break;
            }
            return false;
        },
        '?' => return text.len != 0 and text[0] != '/' and globMatch(pattern[1..], text[1..]),
        else => return text.len != 0 and text[0] == pattern[0] and globMatch(pattern[1..], text[1..]),
    }
}

/// The directory a runner's description goes to: one per command, below
/// `cache_dir`.
pub fn descriptionDir(arena: Allocator, cache_dir: []const u8, command: []const []const u8) Allocator.Error![]const u8 {
    var hasher: std.hash.Wyhash = .init(0);
    for (command) |part| {
        hasher.update(part);
        hasher.update("\x00");
    }
    return std.fmt.allocPrint(arena, "{s}/runners/{x:0>16}", .{ cache_dir, hasher.final() });
}

test "glob patterns" {
    const testing = std.testing;
    try testing.expect(globMatch("*.sdn", "a.sdn"));
    try testing.expect(!globMatch("*.sdn", "dir/a.sdn"));
    try testing.expect(globMatch("**/*.sdn", "a.sdn"));
    try testing.expect(globMatch("**/*.sdn", "x/y/a.sdn"));
    try testing.expect(globMatch("**", "x/y"));
    try testing.expect(globMatch("a?c", "abc"));
    try testing.expect(matchesPath("config/*.sdn", "/home/me/app/config/a.sdn"));
    try testing.expect(!matchesPath("config/*.sdn", "/home/me/app/myconfig/a.sdn"));
    try testing.expect(matchesPath("**/package.sdn", "/p/package.sdn"));
    try testing.expect(matchesPath("/p/*.sdn", "/p/a.sdn"));
    try testing.expect(!matchesPath("/p/*.sdn", "/q/p/a.sdn"));
}

test "a runner describes its schema and libraries" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var host = try @import("test_types.zig").Path.module(gpa);
    defer host.deinit(gpa);
    const test_types = @import("test_types.zig");
    const Path = struct {
        pub const sdn_type = &test_types.Path.path_type;
        pub fn fromOpaque(_: *const @import("Value.zig").Opaque) @This() {
            return .{};
        }
    };
    const Config = struct {
        name: []const u8,
        port: u16 = 80,
        out: ?Path = null,
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/description", .{tmp.sub_path});
    defer gpa.free(dir_path);

    try testing.expect(!try handleArgs(gpa, testing.io, &.{"--other"}, .{}));
    try testing.expect(try handleArgs(gpa, testing.io, &.{ describe_option, dir_path }, .{
        .schema = typed.schemaOf(Config),
        .libraries = &.{.{ .name = "host", .module = &host }},
    }));

    var index = try readIndex(gpa, testing.io, dir_path);
    defer index.deinit();
    try testing.expectEqualStrings("schema.sdn", index.value.schema.?);
    try testing.expectEqual(@as(usize, 1), index.value.libraries.len);
    try testing.expectEqualStrings("host", index.value.libraries[0].name);
    try testing.expectEqualStrings("libraries/host.sdn", index.value.libraries[0].file);

    // The language server's side: load it and check a document with it.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var message: []const u8 = "";
    const loaded = load(arena.allocator(), testing.io, dir_path, &.{}, &message) catch |err| {
        std.debug.print("{s}\n", .{message});
        return err;
    };
    try testing.expectEqualStrings("Path", loaded.libraries[0].module.get("Path").?.value.type.name);
    const analysis = @import("analysis.zig");
    const result = try analysis.analyze(arena.allocator(), "use host\nname: \"$out.dir\"\nport: host.open(.file(\"a\"))\nout: .file(\"x/y\")", .{
        .libraries = loaded.libraries,
        .schema = loaded.schema,
    });
    // `open` is only declared: its result is known when the program runs,
    // and the schema expects an integer.
    try testing.expectEqual(@as(usize, 0), result.sema.errors.len);
    for (result.result.?.errors) |err| std.debug.print("{s}\n", .{err.message});
    try testing.expectEqual(@as(usize, 0), result.result.?.errors.len);
    try testing.expectEqual(@as(usize, 1), result.schema_issues.len);
    try testing.expectEqualStrings("expected an integer, found a string (known when the program runs)", result.schema_issues[0].message);
}
