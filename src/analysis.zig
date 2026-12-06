//! Analyzing a document: the steps every tool runs (CLI, language server,
//! `sdn.eval`), including the document's configuration:
//!
//!     use std.config{
//!       schema: .file("app.schema.sdn"),
//!       libraries: { tools: .file("tools.sdn") },
//!     }
//!
//! 1. Parse, then resolve and evaluate only `std.config` with the program's
//!    libraries.
//! 2. Load the schema and library files it names. The program can override
//!    both; a library of the program wins over one of the same name.
//! 3. Resolve and evaluate the whole document with all libraries, and check
//!    it against the schema.
//!
//! Which libraries each kind of file sees:
//! - documents: the program's libraries and the configured ones,
//! - schema files: `std` and `types`,
//! - library files: `std`, `types`, `lib` and the libraries loaded before.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Node = Ast.Node;
const Sema = @import("Sema.zig");
const Eval = @import("Eval.zig");
const Library = @import("Library.zig");
const schema = @import("schema.zig");
const libfile = @import("libfile.zig");
const stdlib = @import("stdlib.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Type = value_types.Type;

/// Reads files named in `std.config`.
pub const Files = struct {
    context: ?*anyopaque = null,
    read: *const fn (context: ?*anyopaque, arena: Allocator, path: []const u8) anyerror![:0]const u8,
};

/// Files on disk, relative to the working directory.
pub const DiskFiles = struct {
    io: std.Io,

    pub fn files(self: *const DiskFiles) Files {
        return .{ .context = @constCast(self), .read = read };
    }

    fn read(context: ?*anyopaque, arena: Allocator, path: []const u8) anyerror![:0]const u8 {
        const self: *const DiskFiles = @ptrCast(@alignCast(context.?));
        return std.Io.Dir.cwd().readFileAllocOptions(self.io, path, arena, .unlimited, .of(u8), 0);
    }
};

pub const Options = struct {
    /// Libraries the program provides to documents, e.g. `std`. They win
    /// over configured libraries of the same name.
    libraries: []const Library.Named = &.{},
    /// A schema set by the program. The document's schema has no effect then.
    schema: ?*const Type = null,
    /// Don't use the document's schema, even without `schema` (e.g. because
    /// the program checks the document with a Zig type).
    ignore_document_schema: bool = false,
    /// Don't load the libraries the document configures.
    ignore_document_libraries: bool = false,
    /// Reads the files the document names. Without it, naming files is an error.
    files: ?Files = null,
    /// The document's directory; the paths in `std.config` are relative to it.
    base_dir: []const u8 = ".",
    /// Runs `.shell(...)` executions in library files.
    io: ?std.Io = null,
    /// Recognize schema and library files by what they `use`: a file with
    /// `use lib` is a library file and gets `types` and `lib`, a file with
    /// `use types` a schema file and gets `types`. For tools that open any
    /// SDN file (`sdn check`, the language server).
    builtins_by_use: bool = false,
};

pub const Message = struct {
    token: Ast.TokenIndex,
    text: []const u8,
};

pub const Analysis = struct {
    tree: *const Ast,
    sema: *const Sema,
    /// Null if the document has syntax errors.
    result: ?Eval.Result,
    /// The schema in effect: the program's or the document's.
    schema: ?*const Type,
    /// The libraries the document was resolved with.
    libraries: []const Library.Named,
    /// The files the configuration names (normalized paths, also files that
    /// couldn't be read). Editors re-analyze the document when one changes.
    dependencies: []const []const u8,
    /// Problems with what `std.config` names (unreadable or invalid files).
    config_errors: []const Message,
    /// Problems found by checking the document against the schema.
    schema_issues: []const schema.Issue,
    /// The document checked against the schema: defaults filled in, units
    /// converted. Null unless the document evaluated without errors.
    checked: ?Value,

    /// Whether anything went wrong (syntax, names, configuration, evaluation, schema).
    pub fn hasErrors(a: Analysis) bool {
        if (a.tree.errors.len != 0 or a.sema.errors.len != 0 or a.config_errors.len != 0) return true;
        const result = a.result orelse return true;
        return result.errors.len != 0 or a.schema_issues.len != 0;
    }
};

/// Runs all steps. Everything is allocated in `arena`.
pub fn analyze(arena: Allocator, source: [:0]const u8, options_in: Options) Allocator.Error!Analysis {
    const tree = try arena.create(Ast);
    tree.* = try Ast.parse(arena, source);
    const options = options_in;
    // Builtins a schema or library file uses come last: the program's and
    // the configured libraries win.
    const builtins: []const Library.Named = if (options.builtins_by_use) try builtinsFor(arena, tree, options) else &.{};

    // 1. The configuration, with the program's libraries.
    var sema = try arena.create(Sema);
    sema.* = try Sema.analyze(arena, tree, .{ .libraries = try merge(arena, options.libraries, builtins) });
    var config: Config = .{ .arena = arena, .tree = tree, .options = options };
    if (findConfig(tree, sema)) |config_node| {
        const directives = try Eval.evaluateDirectives(arena, tree, sema, .{ .libraries = options.libraries });
        if (directives.declValue(config_node)) |value| try config.load(config_node, value);
    }

    // 2. The whole document with the configured libraries.
    var libraries = try merge(arena, options.libraries, builtins);
    if (config.libraries.items.len != 0) {
        // The program's libraries win over configured ones, which win over builtins.
        libraries = try merge(arena, try merge(arena, options.libraries, config.libraries.items), builtins);
        sema = try arena.create(Sema);
        sema.* = try Sema.analyze(arena, tree, .{ .libraries = libraries });
    }

    var analysis: Analysis = .{
        .tree = tree,
        .sema = sema,
        .result = null,
        .schema = options.schema orelse config.schema,
        .libraries = libraries,
        .config_errors = config.errors.items,
        .dependencies = config.dependencies.items,
        .schema_issues = &.{},
        .checked = null,
    };
    if (tree.errors.len != 0) return analysis;

    const result = try Eval.evaluate(arena, tree, sema, .{ .libraries = libraries });
    analysis.result = result;
    if (result.errors.len != 0) return analysis;

    // 3. The schema.
    if (analysis.schema) |s| {
        var issues: std.ArrayList(schema.Issue) = .empty;
        analysis.checked = try schema.check(arena, result.value, s, &issues);
        analysis.schema_issues = issues.items;
    } else {
        analysis.checked = result.value;
    }
    return analysis;
}

/// `first`, then the libraries of `second` whose names `first` doesn't have.
fn merge(arena: Allocator, first: []const Library.Named, second: []const Library.Named) Allocator.Error![]const Library.Named {
    if (second.len == 0) return first;
    var all: std.ArrayList(Library.Named) = .empty;
    try all.appendSlice(arena, first);
    outer: for (second) |lib| {
        for (first) |taken| if (std.mem.eql(u8, taken.name, lib.name)) continue :outer;
        try all.append(arena, lib);
    }
    return all.items;
}

/// `types` (and `lib`) if the file uses them.
fn builtinsFor(arena: Allocator, tree: *const Ast, options: Options) Allocator.Error![]const Library.Named {
    var uses_types = false;
    var uses_lib = false;
    for (tree.rootItems()) |item| {
        if (tree.nodes.items(.tag)[item] != .use or tree.nodes.items(.data)[item].lhs != 0) continue;
        const name = tree.identifierName(tree.nodes.items(.main_token)[item] + 1);
        if (std.mem.eql(u8, name, "types")) uses_types = true;
        if (std.mem.eql(u8, name, "lib")) uses_lib = true;
    }
    if (!uses_types and !uses_lib) return &.{};

    var libraries: std.ArrayList(Library.Named) = .empty;
    // A library file sees `types` too.
    const types_lib = try arena.create(Library);
    types_lib.* = try schema.createTypesLibrary(arena);
    try libraries.append(arena, .{ .name = "types", .library = types_lib });
    if (uses_lib) {
        const state = try arena.create(libfile.Lib);
        state.* = .{ .io = options.io };
        const lib_lib = try arena.create(Library);
        lib_lib.* = try state.library(arena);
        try libraries.append(arena, .{ .name = "lib", .library = lib_lib });
    }
    return libraries.items;
}

/// The root `use std.config{ ... }` directive, if any.
fn findConfig(tree: *const Ast, sema: *const Sema) ?Node.Index {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    for (tree.rootItems()) |item| {
        if (tags[item] != .use_directive) continue;
        const expr = datas[item].lhs;
        if (tags[expr] != .call_object and tags[expr] != .call) continue;
        switch (sema.targets[datas[expr].lhs]) {
            .member => |m| if (m.value == .function and m.value.function == stdlib.config_function) return item,
            else => {},
        }
    }
    return null;
}

const Config = struct {
    arena: Allocator,
    tree: *const Ast,
    options: Options,
    schema: ?*const Type = null,
    libraries: std.ArrayList(Library.Named) = .empty,
    errors: std.ArrayList(Message) = .empty,
    dependencies: std.ArrayList([]const u8) = .empty,
    /// `types` and `lib` for schema and library files, created on first use.
    builtins: ?struct { types: *Library, lib: *Library } = null,

    fn fail(c: *Config, token: Ast.TokenIndex, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try c.errors.append(c.arena, .{ .token = token, .text = try std.fmt.allocPrint(c.arena, fmt, args) });
    }

    fn load(c: *Config, config_node: Node.Index, value: Value) Allocator.Error!void {
        if (value != .object) return;
        // The object literal, for pointing errors at its fields.
        const call = c.tree.nodes.items(.data)[config_node].lhs;
        const object: ?Node.Index = if (c.tree.nodes.items(.tag)[call] == .call_object) c.tree.nodes.items(.data)[call].rhs else null;
        const fallback = c.tree.nodes.items(.main_token)[config_node];

        for (value.object) |f| {
            const token = fieldToken(c.tree, object, f.name) orelse fallback;
            if (std.mem.eql(u8, f.name, "schema")) {
                if (c.options.schema != null or c.options.ignore_document_schema) continue;
                c.schema = switch (f.value) {
                    .type => |t| t,
                    else => try c.loadSchema(token, f.value.decl_call.args[0].string),
                };
            } else if (std.mem.eql(u8, f.name, "libraries")) {
                if (c.options.ignore_document_libraries) continue;
                const libraries_object = if (object) |o| valueNodeOf(c.tree, o, "libraries") else null;
                for (f.value.object) |library| {
                    const lib_token = if (libraries_object) |o| fieldToken(c.tree, o, library.name) orelse token else token;
                    const loaded = try c.loadLibrary(lib_token, library.value.decl_call.args[0].string) orelse continue;
                    try c.libraries.append(c.arena, .{ .name = library.name, .library = loaded });
                }
            }
        }
    }

    fn readFile(c: *Config, token: Ast.TokenIndex, path: []const u8) Allocator.Error!?struct { []const u8, [:0]const u8 } {
        const files = c.options.files orelse {
            try c.fail(token, "this program doesn't read files named in std.config", .{});
            return null;
        };
        const full = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(c.arena, &.{ c.options.base_dir, path });
        try c.dependencies.append(c.arena, try std.fs.path.resolveAlloc(c.arena, &.{full}));
        const source = files.read(files.context, c.arena, full) catch |err| {
            try c.fail(token, "cannot read '{s}': {t}", .{ full, err });
            return null;
        };
        return .{ full, source };
    }

    fn builtinLibraries(c: *Config) Allocator.Error!@FieldType(Config, "builtins") {
        if (c.builtins == null) {
            const types_lib = try c.arena.create(Library);
            types_lib.* = try schema.createTypesLibrary(c.arena);
            const state = try c.arena.create(libfile.Lib);
            state.* = .{ .io = c.options.io };
            const lib_lib = try c.arena.create(Library);
            lib_lib.* = try state.library(c.arena);
            c.builtins = .{ .types = types_lib, .lib = lib_lib };
        }
        return c.builtins;
    }

    fn findStd(c: *const Config) ?Library.Named {
        for (c.options.libraries) |lib| if (std.mem.eql(u8, lib.name, "std")) return lib;
        return null;
    }

    fn loadSchema(c: *Config, token: Ast.TokenIndex, path: []const u8) Allocator.Error!?*const Type {
        const full, const source = try c.readFile(token, path) orelse return null;
        const builtins = (try c.builtinLibraries()).?;
        var libraries: std.ArrayList(Library.Named) = .empty;
        if (c.findStd()) |std_lib| try libraries.append(c.arena, std_lib);
        try libraries.append(c.arena, .{ .name = "types", .library = builtins.types });
        var message: []const u8 = "";
        return schema.load(c.arena, source, full, libraries.items, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidSchema => {
                try c.fail(token, "{s}", .{message});
                return null;
            },
        };
    }

    fn loadLibrary(c: *Config, token: Ast.TokenIndex, path: []const u8) Allocator.Error!?*Library {
        const full, const source = try c.readFile(token, path) orelse return null;
        const builtins = (try c.builtinLibraries()).?;
        var libraries: std.ArrayList(Library.Named) = .empty;
        if (c.findStd()) |std_lib| try libraries.append(c.arena, std_lib);
        try libraries.append(c.arena, .{ .name = "types", .library = builtins.types });
        try libraries.append(c.arena, .{ .name = "lib", .library = builtins.lib });
        // Libraries loaded before this one can be used by it.
        try libraries.appendSlice(c.arena, c.libraries.items);
        var message: []const u8 = "";
        return libfile.load(c.arena, source, full, libraries.items, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLibrary => {
                try c.fail(token, "{s}", .{message});
                return null;
            },
        };
    }
};

/// The name token of the field `name` in the object literal `object`.
fn fieldToken(tree: *const Ast, object: ?Node.Index, name: []const u8) ?Ast.TokenIndex {
    const o = object orelse return null;
    for (tree.containerItems(o)) |item| {
        if (tree.nodes.items(.tag)[item] != .field) continue;
        const token = tree.nodes.items(.main_token)[item];
        if (std.mem.eql(u8, tree.identifierName(token), name)) return token;
    }
    return null;
}

/// The object literal that is the value of field `name` in `object`.
fn valueNodeOf(tree: *const Ast, object: Node.Index, name: []const u8) ?Node.Index {
    for (tree.containerItems(object)) |item| {
        if (tree.nodes.items(.tag)[item] != .field) continue;
        if (!std.mem.eql(u8, tree.identifierName(tree.nodes.items(.main_token)[item]), name)) continue;
        const value = tree.nodes.items(.data)[item].lhs;
        return if (tree.nodes.items(.tag)[value] == .object) value else null;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// Serves files from memory.
pub const MemoryFiles = struct {
    entries: []const struct { []const u8, [:0]const u8 },

    pub fn files(self: *const MemoryFiles) Files {
        return .{ .context = @constCast(self), .read = read };
    }

    fn read(context: ?*anyopaque, arena: Allocator, path: []const u8) anyerror![:0]const u8 {
        _ = arena;
        const self: *const MemoryFiles = @ptrCast(@alignCast(context.?));
        for (self.entries) |file| if (std.mem.eql(u8, file[0], path)) return file[1];
        return error.FileNotFound;
    }
};

test "a document configures its schema and libraries" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var std_lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer std_lib.deinit(testing.allocator);

    const memory: MemoryFiles = .{ .entries = &.{
        .{ "dir/app.schema.sdn", "use types\nname: types.string\nport: types.int{ default: 80 }" },
        .{ "dir/tools.sdn", "use lib, use types\ngreet: lib.function{ params: [types.string], returns: types.string }\nanswer: 42" },
    } };
    const source =
        \\use std.config{
        \\  schema: .file("app.schema.sdn"),
        \\  libraries: { tools: .file("tools.sdn") },
        \\}
        \\use tools
        \\name: "x$tools.answer"
    ;
    const options: Options = .{
        .libraries = &.{.{ .name = "std", .library = &std_lib }},
        .files = memory.files(),
        .base_dir = "dir",
    };
    const result = try analyze(a, source, options);
    try testing.expect(!result.hasErrors());
    try testing.expectEqualStrings("x42", result.checked.?.object[0].value.string);
    try testing.expectEqual(@as(i64, 80), result.checked.?.object[1].value.int);

    // The program overrides the schema: the document's has no effect.
    var message: []const u8 = "";
    var types_lib = try schema.createTypesLibrary(testing.allocator);
    defer types_lib.deinit(testing.allocator);
    const own = try schema.load(a, "use types\nname: types.int", "own.sdn", &.{.{ .name = "types", .library = &types_lib }}, &message);
    var overridden = options;
    overridden.schema = own;
    const with_own = try analyze(a, source, overridden);
    try testing.expectEqualStrings("expected an integer, found a string", with_own.schema_issues[0].message);

    // Without file access, naming files is an error at the field.
    var no_files = options;
    no_files.files = null;
    const without = try analyze(a, source, no_files);
    try testing.expectEqual(@as(usize, 2), without.config_errors.len);
    try testing.expectEqualStrings("schema", without.tree.tokenSlice(without.config_errors[0].token));
    try testing.expectEqualStrings("tools", without.tree.tokenSlice(without.config_errors[1].token));
}

test "schema and library files are recognized by what they use" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer std_lib.deinit(testing.allocator);
    const options: Options = .{ .libraries = &.{.{ .name = "std", .library = &std_lib }}, .builtins_by_use = true };
    const library_file = try analyze(arena.allocator(), "use lib\nuse types\nf: lib.function{ returns: types.int }", options);
    try testing.expect(!library_file.hasErrors());
    const schema_file = try analyze(arena.allocator(), "use types\nname: types.string", options);
    try testing.expect(!schema_file.hasErrors());
}

test "configured libraries win over recognized builtins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer std_lib.deinit(testing.allocator);
    const memory: MemoryFiles = .{ .entries = &.{.{ "./mine.sdn", "use lib\nanswer: 42" }} };
    // `use lib` means the configured library here, not the builtin one.
    const result = try analyze(arena.allocator(), "use std.config{ libraries: { lib: .file(\"mine.sdn\") } }\nuse lib\nx: lib.answer", .{
        .libraries = &.{.{ .name = "std", .library = &std_lib }},
        .files = memory.files(),
        .builtins_by_use = true,
    });
    try testing.expect(!result.hasErrors());
    try testing.expectEqual(@as(i64, 42), result.checked.?.object[0].value.int);
}

test "documents don't see types and lib" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer std_lib.deinit(testing.allocator);
    const result = try analyze(arena.allocator(), "use types\nuse lib", .{ .libraries = &.{.{ .name = "std", .library = &std_lib }} });
    try testing.expectEqual(@as(usize, 2), result.sema.errors.len);
}

test "errors in configured files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer std_lib.deinit(testing.allocator);
    const memory: MemoryFiles = .{
        .entries = &.{
            // Schema files can't use `lib`.
            .{ "./bad.schema.sdn", "use lib\na: 1" },
        },
    };
    const result = try analyze(arena.allocator(), "use std.config{ schema: .file(\"bad.schema.sdn\"), libraries: { x: .file(\"missing.sdn\") } }", .{
        .libraries = &.{.{ .name = "std", .library = &std_lib }},
        .files = memory.files(),
    });
    try testing.expectEqual(@as(usize, 2), result.config_errors.len);
    try testing.expectEqualStrings("./bad.schema.sdn:1:5: unknown library 'lib'", result.config_errors[0].text);
    try testing.expectEqualStrings("cannot read './missing.sdn': FileNotFound", result.config_errors[1].text);
}

test "the showcase file with its config, library and schema" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer std_lib.deinit(testing.allocator);
    const memory: MemoryFiles = .{ .entries = &.{
        .{ "./test_schema.sdn", @embedFile("test_schema.sdn") },
        .{ "./test_lib.sdn", @embedFile("test_lib.sdn") },
    } };
    const result = try analyze(arena.allocator(), @embedFile("test.sdn"), .{
        .libraries = &.{.{ .name = "std", .library = &std_lib }},
        .files = memory.files(),
        // `lib.screen` runs `echo`.
        .io = testing.io,
    });
    const tree = result.tree;
    for (result.config_errors) |err| std.debug.print("config: {s}\n", .{err.text});
    for (result.sema.errors) |err| std.debug.print("sema: {s}\n", .{tree.tokenSlice(err.token)});
    if (result.result) |r| for (r.errors) |err| std.debug.print("eval: {s}\n", .{err.message});
    for (result.schema_issues) |issue| std.debug.print("schema: {s}\n", .{issue.message});
    try testing.expect(!result.hasErrors());

    const field = struct {
        fn get(v: Value, name: []const u8) Value {
            for (v.object) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
            unreachable;
        }
    }.get;
    const root = result.checked.?;
    const meta = field(root, "meta");
    const app = field(root, "app");
    try testing.expectEqualStrings("showcase-3", field(meta, "fullName").string);
    try testing.expectEqualStrings("hello, however showcase.a.reference only references meta.name", field(meta, "description").string);
    try testing.expectEqualStrings("showcase-experimental", field(app, "name").string);
    try testing.expectEqual(@as(i64, 69), field(app, "size").quantity.number.int);
    try testing.expectEqualStrings("ambient", field(app, "theme").string);
    try testing.expectEqualStrings("showcase is released under the \"MIT License\"\nCopyright (c) 2026, costs $0", field(app, "license").string);
    try testing.expectEqual(@as(usize, 4), field(root, "matrix").list.len);
    // `lib.screen` runs `echo` with the object as JSON.
    try testing.expect(std.mem.startsWith(u8, field(root, "screen").string, "Hi,  {"));
}
