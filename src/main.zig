const std = @import("std");
const Io = std.Io;
const sdn = @import("sdn");
const build_options = @import("build_options");
const sdn_lsp = if (build_options.lsp) @import("sdn_lsp") else void;

const usage =
    \\Usage: sdn <command> [options] <file>
    \\
    \\Commands:
    \\  check <file>      Report syntax, name and evaluation errors
    \\  fmt <file>        Format a file in place
    \\  lib <name>        Write a library (std, types, lib, or one from the
    \\                    library options) as a library file
    \\  lsp               Run the language server on stdin/stdout
    \\                    (needs a build with -Dlsp=true)
    \\  convert <file>    Convert between SDN, JSON and ZON
    \\  ast <file>        Print the syntax tree
    \\  tokens <file>     Print the tokens of a file
    \\
    \\Fmt options:
    \\  --check               Only report whether the file is formatted
    \\  --stdout              Print the result instead of writing the file
    \\
    \\Convert options:
    \\  --from sdn|json|zon   Input format (default: from the file extension)
    \\  --to sdn|json|zon     Output format (default: json for SDN, sdn otherwise)
    \\  -o <file>             Write to a file instead of stdout
    \\
    \\Module options (check, convert, lib, lsp):
    \\  --set <path>=<value>    Set a library member to an SDN value,
    \\                          e.g. --set tools.theme='"dark"'
    \\  --cmd <path>=<command>  Make a library member a function that runs a
    \\                          shell command with the call's arguments and
    \\                          returns its output, e.g. --cmd tools.git=git
    \\  --lib <name>=<file>     Load a library file (written with `use lib`)
    \\                          as the library <name>
    \\  --no-std                Don't provide the std library
    \\
    \\Schema options (check, convert, lsp):
    \\  --schema <file>         Check documents against a schema file. Documents
    \\                          can't choose their own schema then.
    \\
    \\Language server options:
    \\  --runner "<command>"    A program that reads the documents with its own
    \\                          schema and libraries; it is run with
    \\                          `--sdn-describe <dir>`. Editors can also name
    \\                          runners in `initializationOptions`.
    \\
;

const Command = enum { tokens, ast, check, fmt, convert, lib, lsp };
const Format = sdn.convert.Format;

const Options = struct {
    command: Command,
    path: []const u8 = "",
    from: ?Format = null,
    to: ?Format = null,
    output: ?[]const u8 = null,
    schema: ?[]const u8 = null,
    no_std: bool = false,
    check: bool = false,
    stdout: bool = false,
    /// `--set` and `--cmd`, in order.
    overrides: std.ArrayList(Override) = .empty,
    /// `--lib name=file`, in order.
    lib_files: std.ArrayList(struct { name: []const u8, path: []const u8 }) = .empty,
    /// `--runner "<command>"`, split at spaces.
    runners: std.ArrayList([]const []const u8) = .empty,

    const Override = struct {
        kind: enum { value, command },
        path: []const u8,
        text: []const u8,
    };
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    if (args.len < 2) {
        try out.writeAll(usage);
        return;
    }
    const options = try parseArgs(arena, args);

    if (options.command == .lib) {
        const libraries = try buildLibraries(arena, io, options);
        // The builtins for schema and library files can be written too.
        const types_lib = try arena.create(sdn.Module);
        types_lib.* = try sdn.createTypesLibrary(arena);
        const lib_lib = try arena.create(sdn.Module);
        lib_lib.* = try sdn.libfile.createLibLibrary(arena);
        var all: std.ArrayList(sdn.Module.Named) = .empty;
        try all.appendSlice(arena, libraries);
        try all.appendSlice(arena, &.{ .{ .name = "types", .module = types_lib }, .{ .name = "lib", .module = lib_lib } });

        const name = options.path;
        const lib = for (all.items) |named| {
            if (std.mem.eql(u8, named.name, name)) break named.module;
        } else fatal("unknown library '{s}'", .{name});
        const result = try sdn.libgen.generate(arena, name, lib);
        if (options.output) |output| {
            Io.Dir.cwd().writeFile(io, .{ .sub_path = output, .data = result.text }) catch |err|
                fatal("cannot write '{s}': {t}", .{ output, err });
        } else {
            try out.writeAll(result.text);
        }
        return;
    }

    if (options.command == .lsp) {
        if (comptime build_options.lsp) {
            const setup = try buildSetup(arena, io, options);
            var runners: std.ArrayList(sdn_lsp.RunnerConfig) = .empty;
            for (options.runners.items) |command| try runners.append(arena, .{ .command = command });
            try sdn_lsp.runStdio(init.gpa, io, .{
                .libraries = setup.libraries,
                .schema = setup.schema,
                .runners = runners.items,
                .cache_dir = try cacheDir(arena, init.environ_map),
            });
            return;
        } else {
            fatal("sdn was built without the language server, rebuild with 'zig build -Dlsp=true'", .{});
        }
    }

    const source = Io.Dir.cwd().readFileAllocOptions(io, options.path, arena, .unlimited, .of(u8), 0) catch |err|
        fatal("cannot read '{s}': {t}", .{ options.path, err });

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const err_out = &stderr_writer.interface;
    defer err_out.flush() catch {};

    switch (options.command) {
        .lsp, .lib => unreachable,
        .tokens => try dumpTokens(out, source),
        .ast => {
            var tree = try sdn.Ast.parse(arena, source);
            try tree.dump(out);
            var diagnostics: Diagnostics = .{ .w = err_out, .tree = &tree, .path = options.path };
            for (tree.errors) |err| try diagnostics.report(err, sdn.Ast.renderError, tree);
            if (diagnostics.count != 0) exit(out, err_out);
        },
        .check => {
            const setup = try buildSetup(arena, io, options);
            _ = try evaluateSdn(arena, err_out, options.path, source, setup) orelse exit(out, err_out);
        },
        .convert => try convertFile(arena, io, options, source, out, err_out),
        .fmt => {
            var tree = try sdn.Ast.parse(arena, source);
            var diagnostics: Diagnostics = .{ .w = err_out, .tree = &tree, .path = options.path };
            for (tree.errors) |err| try diagnostics.report(err, sdn.Ast.renderError, tree);
            if (diagnostics.count != 0) exit(out, err_out);

            var report: sdn.render.Report = .{};
            const formatted = sdn.render.format(arena, &tree, &report) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.HasSyntaxErrors => unreachable,
                error.CommentLost => fatal("{s}:{d}: cannot format: comments inside expressions are not supported yet", .{ options.path, report.line }),
                error.ChangedMeaning => fatal("{s}: formatting would change the meaning of the file; this is a bug in sdn fmt", .{options.path}),
            };
            if (options.stdout) {
                try out.writeAll(formatted);
            } else if (!std.mem.eql(u8, formatted, source)) {
                if (options.check) {
                    try out.print("{s}\n", .{options.path});
                    exit(out, err_out);
                }
                Io.Dir.cwd().writeFile(io, .{ .sub_path = options.path, .data = formatted }) catch |err|
                    fatal("cannot write '{s}': {t}", .{ options.path, err });
            }
        },
    }
}

/// `$XDG_CACHE_HOME/sdn`, else `~/.cache/sdn`.
fn cacheDir(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (environ.get("XDG_CACHE_HOME")) |dir| if (dir.len != 0) return std.fs.path.join(arena, &.{ dir, "sdn" });
    if (environ.get("HOME")) |home| return std.fs.path.join(arena, &.{ home, ".cache", "sdn" });
    if (environ.get("LOCALAPPDATA")) |dir| return std.fs.path.join(arena, &.{ dir, "sdn" });
    return ".sdn-cache";
}

fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) !Options {
    var options: Options = .{
        .command = std.meta.stringToEnum(Command, args[1]) orelse
            fatal("unknown command '{s}'\n{s}", .{ args[1], usage }),
    };
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const takes_value = std.mem.eql(u8, arg, "--from") or std.mem.eql(u8, arg, "--to") or
            std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--set") or std.mem.eql(u8, arg, "--cmd") or
            std.mem.eql(u8, arg, "--schema") or std.mem.eql(u8, arg, "--lib") or std.mem.eql(u8, arg, "--runner");
        if (takes_value) {
            i += 1;
            if (i == args.len) fatal("'{s}' needs a value", .{arg});
            const value = args[i];
            if (std.mem.eql(u8, arg, "--from") or std.mem.eql(u8, arg, "--to")) {
                const format = std.meta.stringToEnum(Format, value) orelse
                    fatal("unknown format '{s}', expected sdn, json or zon", .{value});
                if (arg[2] == 'f') options.from = format else options.to = format;
            } else if (std.mem.eql(u8, arg, "-o")) {
                options.output = value;
            } else if (std.mem.eql(u8, arg, "--schema")) {
                options.schema = value;
            } else if (std.mem.eql(u8, arg, "--runner")) {
                var parts: std.ArrayList([]const u8) = .empty;
                var it = std.mem.tokenizeScalar(u8, value, ' ');
                while (it.next()) |part| try parts.append(arena, part);
                if (parts.items.len == 0) fatal("'--runner' needs a command", .{});
                try options.runners.append(arena, parts.items);
            } else if (std.mem.eql(u8, arg, "--lib")) {
                const eq = std.mem.indexOfScalar(u8, value, '=') orelse
                    fatal("'--lib' expects <name>=<file>, found '{s}'", .{value});
                try options.lib_files.append(arena, .{ .name = value[0..eq], .path = value[eq + 1 ..] });
            } else {
                const eq = std.mem.indexOfScalar(u8, value, '=') orelse
                    fatal("'{s}' expects <path>=<value>, found '{s}'", .{ arg, value });
                try options.overrides.append(arena, .{
                    .kind = if (std.mem.eql(u8, arg, "--set")) .value else .command,
                    .path = value[0..eq],
                    .text = value[eq + 1 ..],
                });
            }
        } else if (std.mem.eql(u8, arg, "--no-std")) {
            options.no_std = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            options.check = true;
        } else if (std.mem.eql(u8, arg, "--stdout")) {
            options.stdout = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            fatal("unknown option '{s}'\n{s}", .{ arg, usage });
        } else {
            if (options.path.len != 0) fatal("only one file can be given", .{});
            options.path = arg;
        }
    }
    if (options.path.len == 0 and options.command != .lsp) fatal("usage: sdn {t} [options] <file>", .{options.command});
    return options;
}

fn buildLibraries(
    arena: std.mem.Allocator,
    io: Io,
    options: Options,
) ![]const sdn.Module.Named {
    var libs: sdn.overrides.Libraries = .{};
    if (!options.no_std) {
        const std_lib = try libs.add(arena, "std", "");
        std_lib.* = try sdn.createStdLibrary(arena);
    }
    // `types` and `lib` are only for library files.
    const types_lib = try arena.create(sdn.Module);
    types_lib.* = try sdn.createTypesLibrary(arena);
    const lib_lib = try arena.create(sdn.Module);
    lib_lib.* = try sdn.libfile.createLibLibrary(arena);

    // Library files may use the libraries loaded before them.
    for (options.lib_files.items) |file| {
        const source = Io.Dir.cwd().readFileAllocOptions(io, file.path, arena, .unlimited, .of(u8), 0) catch |err|
            fatal("cannot read library '{s}': {t}", .{ file.path, err });
        var file_libraries: std.ArrayList(sdn.Module.Named) = .empty;
        try file_libraries.appendSlice(arena, try libs.named(arena));
        try file_libraries.append(arena, .{ .name = "types", .module = types_lib });
        try file_libraries.append(arena, .{ .name = "lib", .module = lib_lib });
        var message: []const u8 = "";
        const loaded = sdn.libfile.load(arena, source, file.path, file_libraries.items, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLibrary => fatal("{s}", .{message}),
        };
        const slot = try libs.add(arena, file.name, loaded.doc);
        slot.* = loaded.*;
    }
    for (options.overrides.items) |override| {
        const result = switch (override.kind) {
            .value => blk: {
                const value = sdn.overrides.parseValue(arena, override.text) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidValue => fatal("--set {s}: '{s}' is not a valid SDN value (strings need quotes)", .{ override.path, override.text }),
                };
                break :blk libs.setValue(arena, override.path, value);
            },
            .command => blk: {
                const command = try arena.create(sdn.overrides.Command);
                command.* = .{ .command = override.text, .io = io };
                break :blk libs.setCommand(arena, override.path, command);
            },
        };
        result catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPath => fatal("invalid library path '{s}', expected <library>.<name>", .{override.path}),
        };
    }
    return libs.named(arena);
}

/// Libraries, schema and file access for evaluating documents.
const Setup = struct {
    libraries: []const sdn.Module.Named,
    /// From `--schema`; the document's own schema has no effect then.
    schema: ?*const sdn.Type,
    files: *const sdn.analysis.DiskFiles,
    io: Io,
};

fn buildSetup(arena: std.mem.Allocator, io: Io, options: Options) !Setup {
    const libraries = try buildLibraries(arena, io, options);
    const files = try arena.create(sdn.analysis.DiskFiles);
    files.* = .{ .io = io };
    var schema: ?*const sdn.Type = null;
    if (options.schema) |path| {
        const source = Io.Dir.cwd().readFileAllocOptions(io, path, arena, .unlimited, .of(u8), 0) catch |err|
            fatal("cannot read schema '{s}': {t}", .{ path, err });
        // Schemas see the libraries (for their types) and `types`.
        var schema_libraries: std.ArrayList(sdn.Module.Named) = .empty;
        for (libraries) |lib| if (!std.mem.eql(u8, lib.name, "types") and !std.mem.eql(u8, lib.name, "lib")) try schema_libraries.append(arena, lib);
        const types_lib = try arena.create(sdn.Module);
        types_lib.* = try sdn.createTypesLibrary(arena);
        try schema_libraries.append(arena, .{ .name = "types", .module = types_lib });
        var message: []const u8 = "";
        schema = sdn.schema.load(arena, source, path, schema_libraries.items, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidSchema => fatal("{s}", .{message}),
        };
    }
    return .{ .libraries = libraries, .schema = schema, .files = files, .io = io };
}

/// Parses, configures, resolves, evaluates and checks an SDN file (see
/// `sdn.analysis`). Prints all errors and returns the checked value, or
/// null if there were errors.
fn evaluateSdn(
    arena: std.mem.Allocator,
    err_out: *Io.Writer,
    path: []const u8,
    source: [:0]const u8,
    setup: Setup,
) !?sdn.Value {
    const result = try sdn.analysis.analyze(arena, source, .{
        .libraries = setup.libraries,
        .schema = setup.schema,
        .files = setup.files.files(),
        .base_dir = std.fs.path.dirname(path) orelse ".",
        // `sdn check` also checks schema and library files.
        .builtins_by_use = true,
    });
    const tree = result.tree;
    var diagnostics: Diagnostics = .{ .w = err_out, .tree = tree, .path = path };

    for (tree.errors) |err| try diagnostics.report(err, sdn.Ast.renderError, tree.*);
    for (result.config_errors) |err| try diagnostics.report(err, renderConfigError, {});
    if (diagnostics.count != 0) return null;
    for (result.sema.errors) |err| try diagnostics.report(err, sdn.Sema.renderError, result.sema.*);
    if (diagnostics.count != 0) return null;
    if (result.result) |r| for (r.errors) |err| try diagnostics.report(err, renderMessage, {});
    if (diagnostics.count != 0) return null;
    for (result.schema_issues) |issue| try diagnostics.reportIssue(issue);
    if (diagnostics.count != 0) return null;
    return result.checked;
}

fn renderConfigError(_: void, err: sdn.analysis.Message, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(err.text);
}

fn renderMessage(_: void, err: sdn.Eval.Error, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(err.message);
}

fn convertFile(
    arena: std.mem.Allocator,
    io: Io,
    options: Options,
    source: [:0]const u8,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    const from = options.from orelse formatOf(options.path) orelse
        fatal("cannot tell the format of '{s}', use --from", .{options.path});
    const to = options.to orelse if (from == .sdn) Format.json else Format.sdn;

    var report: sdn.convert.Report = .{ .arena = arena };
    const value = switch (from) {
        .sdn => try evaluateSdn(arena, err_out, options.path, source, try buildSetup(arena, io, options)) orelse
            exit(out, err_out),
        .json => sdn.convert.parseJson(source, &report),
        .zon => sdn.convert.parseZon(source, &report),
    } catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError, error.Unsupported => fatal("{s}: {s}", .{ options.path, report.message }),
    };

    var result: Io.Writer.Allocating = .init(arena);
    sdn.convert.write(to, value, &result.writer, &report) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => fatal("cannot convert to {t}: {s}", .{ to, report.message }),
    };
    for (report.skipped.items) |skipped| {
        try err_out.print("info: left out '{s}': {s}\n", .{ skipped.path, skipped.reason });
    }

    if (options.output) |output| {
        Io.Dir.cwd().writeFile(io, .{ .sub_path = output, .data = result.written() }) catch |err|
            fatal("cannot write '{s}': {t}", .{ output, err });
    } else {
        try out.writeAll(result.written());
    }
}

fn formatOf(path: []const u8) ?Format {
    const ext = std.fs.path.extension(path);
    if (ext.len < 2) return null;
    return std.meta.stringToEnum(Format, ext[1..]);
}

/// Flushes both outputs and exits with status 1.
fn exit(out: *Io.Writer, err_out: *Io.Writer) noreturn {
    out.flush() catch {};
    err_out.flush() catch {};
    std.process.exit(1);
}

/// Prints errors as `file:line:col: error: message` with the source line.
const Diagnostics = struct {
    w: *Io.Writer,
    tree: *const sdn.Ast,
    path: []const u8,
    count: usize = 0,

    /// A schema problem, at the field it is about.
    fn reportIssue(d: *Diagnostics, issue: sdn.schema.Issue) !void {
        d.count += 1;
        const token = sdn.Value.SourceToken.in(issue.at, d.tree) orelse d.tree.locatePath(issue.path) orelse {
            try d.w.print("{s}: error: ", .{d.path});
            try writeIssue(d.w, issue);
            return;
        };
        const loc = d.tree.tokenLocation(token);
        try d.w.print("{s}:{d}:{d}: error: ", .{ d.path, loc.line + 1, loc.column + 1 });
        try writeIssue(d.w, issue);
        try d.w.print("{s}\n", .{d.tree.source[loc.line_start..loc.line_end]});
        try d.w.splatByteAll(' ', loc.column);
        try d.w.writeAll("^\n");
    }

    fn writeIssue(w: *Io.Writer, issue: sdn.schema.Issue) !void {
        if (issue.path.len != 0) {
            try sdn.Ast.formatPath(issue.path, w);
            try w.writeAll(": ");
        }
        try w.print("{s}\n", .{issue.message});
    }

    fn report(d: *Diagnostics, err: anytype, render: anytype, context: anytype) !void {
        d.count += 1;
        const loc = d.tree.tokenLocation(err.token);
        try d.w.print("{s}:{d}:{d}: error: ", .{ d.path, loc.line + 1, loc.column + 1 });
        try render(context, err, d.w);
        try d.w.writeByte('\n');
        // Show the line with a caret under the error.
        try d.w.print("{s}\n", .{d.tree.source[loc.line_start..loc.line_end]});
        try d.w.splatByteAll(' ', loc.column);
        try d.w.writeAll("^\n");
    }
};

fn dumpTokens(out: *Io.Writer, source: [:0]const u8) !void {
    var tokenizer: sdn.Tokenizer = .init(source);
    while (true) {
        const token = tokenizer.next();
        const line = tokenizer.line + 1;
        try out.print("[{d: >2}] {d: >5}..{d: <5} {t: <26} {f}\n", .{
            line,
            token.loc.start,
            token.loc.end,
            token.tag,
            std.zig.fmtString(source[token.loc.start..token.loc.end]),
        });
        if (token.tag == .eof or token.tag == .invalid) break;
    }
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("error: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
