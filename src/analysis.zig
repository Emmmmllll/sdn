//! Analyzing a document: the steps every tool runs (CLI, language server,
//! `sdn.eval`), including the document's configuration:
//!
//!     use std.schema(.file("app.schema.sdn"))
//!     use std.library{ tools: .file("tools.sdn") }
//!
//! 1. Parse, then resolve and evaluate only the `std.schema` and `std.library`
//!    directives with the program's libraries.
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
const Module = @import("Module.zig");
const schema = @import("schema.zig");
const libfile = @import("libfile.zig");
const stdlib = @import("stdlib.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Type = value_types.Type;

/// Reads files named in `std.schema` and `std.library`.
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
    libraries: []const Module.Named = &.{},
    /// A schema set by the program. The document's schema has no effect then.
    schema: ?*const Type = null,
    /// The type documents are read into, without checking against it
    /// (`sdn.eval(T)` checks itself): only used to resolve `.file(...)`
    /// in fields while evaluating.
    expected: ?*const Type = null,
    /// Don't use the document's schema, even without `schema` (e.g. because
    /// the program checks the document with a Zig type).
    ignore_document_schema: bool = false,
    /// Don't load the libraries the document configures.
    ignore_document_libraries: bool = false,
    /// Reads the files the document names. Without it, naming files is an error.
    files: ?Files = null,
    /// The document's directory; the paths in `std.schema` and `std.library` are relative to it.
    base_dir: []const u8 = ".",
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
    libraries: []const Module.Named,
    /// The files the configuration names (normalized paths, also files that
    /// couldn't be read). Editors re-analyze the document when one changes.
    dependencies: []const []const u8,
    /// Problems with what `std.schema` and `std.library` name (unreadable or invalid files).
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
pub fn analyze(arena: Allocator, source: [:0]const u8, options: Options) Allocator.Error!Analysis {
    const tree = try arena.create(Ast);
    tree.* = try Ast.parse(arena, source);
    var analysis = try resolve(arena, tree, options);
    if (tree.errors.len != 0) return analysis;

    const result = try Eval.evaluate(arena, tree, analysis.sema, .{
        .libraries = analysis.libraries,
        .expected = analysis.schema orelse options.expected,
    });
    try checkResult(arena, &analysis, result);
    return analysis;
}

/// Steps 1 and 2 of `analyze` on a parsed tree: the configuration and the
/// names. `result` is null; evaluate the document with `analysis.sema` and
/// `analysis.libraries`, then call `checkResult`.
pub fn resolve(arena: Allocator, tree: *const Ast, options: Options) Allocator.Error!Analysis {
    // Builtins a schema or library file uses come last: the program's and
    // the configured libraries win.
    const builtins: []const Module.Named = if (options.builtins_by_use) try builtinsFor(arena, tree) else &.{};

    // 1. The configuration, with the program's libraries.
    var sema = try arena.create(Sema);
    sema.* = try Sema.analyze(arena, tree, .{ .libraries = try merge(arena, options.libraries, builtins) });
    var config: Config = .{ .arena = arena, .tree = tree, .options = options };
    if (hasConfig(tree, sema)) {
        const directives = try Eval.evaluateDirectives(arena, tree, sema, .{ .libraries = options.libraries });
        try config.loadAll(sema, directives);
    }

    // 2. The whole document with the configured libraries.
    var libraries = try merge(arena, options.libraries, builtins);
    if (config.libraries.items.len != 0) {
        // The program's libraries win over configured ones, which win over builtins.
        libraries = try merge(arena, try merge(arena, options.libraries, config.libraries.items), builtins);
        sema = try arena.create(Sema);
        sema.* = try Sema.analyze(arena, tree, .{ .libraries = libraries });
    }

    return .{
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
}

/// Step 3 of `analyze`: stores the evaluation `result` and checks it
/// against the schema.
pub fn checkResult(arena: Allocator, analysis: *Analysis, result: Eval.Result) Allocator.Error!void {
    analysis.result = result;
    analysis.schema_issues = &.{};
    analysis.checked = null;
    if (result.errors.len != 0) return;

    // 3. The schema.
    if (analysis.schema) |s| {
        var issues: std.ArrayList(schema.Issue) = .empty;
        analysis.checked = try schema.check(arena, result.value, s, &issues);
        analysis.schema_issues = issues.items;
    } else {
        analysis.checked = result.value;
    }
}

/// `first`, then the libraries of `second` whose names `first` doesn't have.
fn merge(arena: Allocator, first: []const Module.Named, second: []const Module.Named) Allocator.Error![]const Module.Named {
    if (second.len == 0) return first;
    var all: std.ArrayList(Module.Named) = .empty;
    try all.appendSlice(arena, first);
    outer: for (second) |lib| {
        for (first) |taken| if (std.mem.eql(u8, taken.name, lib.name)) continue :outer;
        try all.append(arena, lib);
    }
    return all.items;
}

/// `types` (and `lib`) if the file uses them.
fn builtinsFor(arena: Allocator, tree: *const Ast) Allocator.Error![]const Module.Named {
    var uses_types = false;
    var uses_lib = false;
    for (tree.rootItems()) |item| {
        if (tree.nodes.items(.tag)[item] != .use or tree.nodes.items(.data)[item].lhs != 0) continue;
        const name = tree.identifierName(tree.nodes.items(.main_token)[item] + 1);
        if (std.mem.eql(u8, name, "types")) uses_types = true;
        if (std.mem.eql(u8, name, "lib")) uses_lib = true;
    }
    if (!uses_types and !uses_lib) return &.{};

    var libraries: std.ArrayList(Module.Named) = .empty;
    // A library file sees `types` too.
    const types_lib = try arena.create(Module);
    types_lib.* = try schema.createTypesLibrary(arena);
    try libraries.append(arena, .{ .name = "types", .module = types_lib });
    if (uses_lib) {
        const lib_lib = try arena.create(Module);
        lib_lib.* = try libfile.createLibLibrary(arena);
        try libraries.append(arena, .{ .name = "lib", .module = lib_lib });
    }
    return libraries.items;
}

const ConfigKind = enum { schema, library };

/// Whether the root `use` directive `item` calls `std.schema` or `std.library`.
fn configKind(tree: *const Ast, sema: *const Sema, item: Node.Index) ?ConfigKind {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    if (tags[item] != .use_directive) return null;
    const expr = datas[item].lhs;
    if (tags[expr] != .call_object and tags[expr] != .call) return null;
    const m = switch (sema.targets[datas[expr].lhs]) {
        .member => |m| m,
        else => return null,
    };
    if (m.value != .function) return null;
    if (m.value.function == stdlib.schema_function) return .schema;
    if (m.value.function == stdlib.library_function) return .library;
    return null;
}

fn hasConfig(tree: *const Ast, sema: *const Sema) bool {
    for (tree.rootItems()) |item| if (configKind(tree, sema, item) != null) return true;
    return false;
}

/// The single argument node of a call (`f(x)` or `f{ ... }`), if any.
fn argNode(tree: *const Ast, call: Node.Index) ?Node.Index {
    const data = tree.nodes.items(.data)[call];
    if (tree.nodes.items(.tag)[call] == .call_object) return data.rhs;
    const c = tree.extraData(data.rhs, Node.Call);
    const args = tree.extraRange(c.args_start, c.args_end);
    return if (args.len == 1) args[0] else null;
}

const Config = struct {
    arena: Allocator,
    tree: *const Ast,
    options: Options,
    schema: ?*const Type = null,
    libraries: std.ArrayList(Module.Named) = .empty,
    errors: std.ArrayList(Message) = .empty,
    dependencies: std.ArrayList([]const u8) = .empty,
    /// `types` and `lib` for schema and library files, created on first use.
    builtins: ?struct { types: *Module, lib: *Module } = null,

    fn fail(c: *Config, token: Ast.TokenIndex, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try c.errors.append(c.arena, .{ .token = token, .text = try std.fmt.allocPrint(c.arena, fmt, args) });
    }

    /// Loads what the `std.schema` and `std.library` directives name.
    fn loadAll(c: *Config, sema: *const Sema, directives: Eval.Result) Allocator.Error!void {
        var schema_directive: ?Node.Index = null;
        // Libraries first: the schema file can use them.
        for ([_]ConfigKind{ .library, .schema }) |pass| for (c.tree.rootItems()) |item| {
            const kind = configKind(c.tree, sema, item) orelse continue;
            if (kind != pass) continue;
            const call = c.tree.nodes.items(.data)[item].lhs;
            // `schema` in `std.schema(...)`, `lib` in `std.library{ ... }`.
            const name_token = c.tree.lastToken(c.tree.nodes.items(.data)[call].lhs);
            switch (kind) {
                .schema => {
                    if (schema_directive != null) {
                        try c.fail(name_token, "the schema is already set by an earlier `use std.schema(...)`", .{});
                        continue;
                    }
                    schema_directive = item;
                },
                .library => {},
            }
            // Errors in the directive itself are reported by the evaluator.
            const value = directives.declValue(item) orelse continue;
            switch (kind) {
                .schema => {
                    if (c.options.schema != null or c.options.ignore_document_schema) continue;
                    c.schema = try c.loadSchema(name_token, schema.sourcePath(value) orelse continue);
                },
                .library => {
                    if (c.options.ignore_document_libraries) continue;
                    const object = if (argNode(c.tree, call)) |arg| (if (c.tree.nodes.items(.tag)[arg] == .object) arg else null) else null;
                    for (value.object) |library| {
                        const token = fieldToken(c.tree, object, library.name) orelse name_token;
                        if (c.findConfigured(library.name)) {
                            try c.fail(token, "the library '{s}' is already configured", .{library.name});
                            continue;
                        }
                        const loaded = try c.loadLibrary(token, schema.sourcePath(library.value) orelse continue) orelse continue;
                        try c.libraries.append(c.arena, .{ .name = library.name, .module = loaded });
                    }
                },
            }
        };
        // In document order, although libraries were loaded first.
        std.sort.block(Message, c.errors.items, {}, struct {
            fn lessThan(_: void, x: Message, y: Message) bool {
                return x.token < y.token;
            }
        }.lessThan);
    }

    fn findConfigured(c: *const Config, name: []const u8) bool {
        for (c.libraries.items) |lib| if (std.mem.eql(u8, lib.name, name)) return true;
        return false;
    }

    fn readFile(c: *Config, token: Ast.TokenIndex, path: []const u8) Allocator.Error!?struct { []const u8, [:0]const u8 } {
        const files = c.options.files orelse {
            try c.fail(token, "this program doesn't read files named in `std.schema` or `std.library`", .{});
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
            const types_lib = try c.arena.create(Module);
            types_lib.* = try schema.createTypesLibrary(c.arena);
            const lib_lib = try c.arena.create(Module);
            lib_lib.* = try libfile.createLibLibrary(c.arena);
            c.builtins = .{ .types = types_lib, .lib = lib_lib };
        }
        return c.builtins;
    }

    fn findStd(c: *const Config) ?Module.Named {
        for (c.options.libraries) |lib| if (std.mem.eql(u8, lib.name, "std")) return lib;
        return null;
    }

    fn loadSchema(c: *Config, token: Ast.TokenIndex, path: []const u8) Allocator.Error!?*const Type {
        const full, const source = try c.readFile(token, path) orelse return null;
        const builtins = (try c.builtinLibraries()).?;
        // The program's and the configured libraries (types of a runner's
        // library: `src: pkg.Path`), and `types`.
        const libraries = try merge(c.arena, try merge(c.arena, c.options.libraries, c.libraries.items), &.{.{ .name = "types", .module = builtins.types }});
        var message: []const u8 = "";
        return schema.load(c.arena, source, full, libraries, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidSchema => {
                try c.fail(token, "{s}", .{message});
                return null;
            },
        };
    }

    fn loadLibrary(c: *Config, token: Ast.TokenIndex, path: []const u8) Allocator.Error!?*Module {
        const full, const source = try c.readFile(token, path) orelse return null;
        const builtins = (try c.builtinLibraries()).?;
        var libraries: std.ArrayList(Module.Named) = .empty;
        if (c.findStd()) |std_lib| try libraries.append(c.arena, std_lib);
        try libraries.append(c.arena, .{ .name = "types", .module = builtins.types });
        try libraries.append(c.arena, .{ .name = "lib", .module = builtins.lib });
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
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);

    const memory: MemoryFiles = .{ .entries = &.{
        .{ "dir/app.schema.sdn", "use types\nname: types.string\nport: types.int orelse 80" },
        .{ "dir/tools.sdn", "use lib, use types\ngreet: lib.function{ params: [types.string], returns: types.string }\nanswer: 42" },
    } };
    const source =
        \\use std.schema(.file("app.schema.sdn"))
        \\use std.library{ tools: .file("tools.sdn") }
        \\use tools
        \\name: "x$tools.answer"
    ;
    const options: Options = .{
        .libraries = &.{.{ .name = "std", .module = &std_lib }},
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
    const own = try schema.load(a, "use types\nname: types.int", "own.sdn", &.{.{ .name = "types", .module = &types_lib }}, &message);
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
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    const options: Options = .{ .libraries = &.{.{ .name = "std", .module = &std_lib }}, .builtins_by_use = true };
    const library_file = try analyze(arena.allocator(), "use lib\nuse types\nf: lib.function{ returns: types.int }", options);
    try testing.expect(!library_file.hasErrors());
    const schema_file = try analyze(arena.allocator(), "use types\nname: types.string", options);
    try testing.expect(!schema_file.hasErrors());
}

test "configured libraries win over recognized builtins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    const memory: MemoryFiles = .{ .entries = &.{.{ "./mine.sdn", "use lib\nanswer: 42" }} };
    // `use lib` means the configured library here, not the builtin one.
    const result = try analyze(arena.allocator(), "use std.library{ lib: .file(\"mine.sdn\") }\nuse lib\nx: lib.answer", .{
        .libraries = &.{.{ .name = "std", .module = &std_lib }},
        .files = memory.files(),
        .builtins_by_use = true,
    });
    try testing.expect(!result.hasErrors());
    try testing.expectEqual(@as(i64, 42), result.checked.?.object[0].value.int);
}

test "several std.library directives, std.schema only once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    const memory: MemoryFiles = .{ .entries = &.{
        .{ "./a.sdn", "x: 1" },
        .{ "./b.sdn", "y: 2" },
        .{ "./s.sdn", "use types\nv: types.int" },
    } };
    const options: Options = .{
        .libraries = &.{.{ .name = "std", .module = &std_lib }},
        .files = memory.files(),
    };
    // Both forms of the call; the libraries add up.
    const ok = try analyze(arena.allocator(), "use std.library({ a: .file(\"a.sdn\") })\nuse std.library{ b: .file(\"b.sdn\") }\nuse a, use b\nv: a.x + b.y", options);
    try testing.expect(!ok.hasErrors());
    try testing.expectEqual(@as(i64, 3), ok.checked.?.object[0].value.int);

    const twice = try analyze(arena.allocator(),
        \\use std.schema(.file("s.sdn"))
        \\use std.schema(.file("s.sdn"))
        \\use std.library{ a: .file("a.sdn") }
        \\use std.library{ a: .file("b.sdn") }
        \\v: 1
    , options);
    try testing.expectEqual(@as(usize, 2), twice.config_errors.len);
    try testing.expectEqualStrings("the schema is already set by an earlier `use std.schema(...)`", twice.config_errors[0].text);
    try testing.expectEqual(@as(u32, 1), twice.tree.tokenLocation(twice.config_errors[0].token).line);
    try testing.expectEqualStrings("the library 'a' is already configured", twice.config_errors[1].text);
}

test "documents don't see types and lib" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    const result = try analyze(arena.allocator(), "use types\nuse lib", .{ .libraries = &.{.{ .name = "std", .module = &std_lib }} });
    try testing.expectEqual(@as(usize, 2), result.sema.errors.len);
}

test "errors in configured files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    const memory: MemoryFiles = .{
        .entries = &.{
            // Schema files can't use `lib`.
            .{ "./bad.schema.sdn", "use lib\na: 1" },
        },
    };
    const result = try analyze(arena.allocator(), "use std.schema(.file(\"bad.schema.sdn\"))\nuse std.library{ x: .file(\"missing.sdn\") }", .{
        .libraries = &.{.{ .name = "std", .module = &std_lib }},
        .files = memory.files(),
    });
    try testing.expectEqual(@as(usize, 2), result.config_errors.len);
    try testing.expectEqualStrings("./bad.schema.sdn:1:5: unknown library 'lib'", result.config_errors[0].text);
    try testing.expectEqualStrings("cannot read './missing.sdn': FileNotFound", result.config_errors[1].text);
}

test "the showcase file with its config, library and schema" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    const memory: MemoryFiles = .{ .entries = &.{
        .{ "./test_schema.sdn", @embedFile("test_schema.sdn") },
        .{ "./test_lib.sdn", @embedFile("test_lib.sdn") },
    } };
    const result = try analyze(arena.allocator(), @embedFile("test.sdn"), .{
        .libraries = &.{.{ .name = "std", .module = &std_lib }},
        .files = memory.files(),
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
    // `lib.greet` runs a lambda from the library file.
    try testing.expectEqualStrings("Hi, Test", field(root, "greeting").string);
}
