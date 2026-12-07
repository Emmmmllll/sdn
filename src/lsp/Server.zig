//! The SDN language server, built on zigtools' lsp_kit.
//!
//! The editor features themselves live in `sdn.ide`; this file translates
//! between LSP messages and byte offsets.
//!
//! Host programs can start the server with their own libraries:
//!
//!     try sdn_lsp.runStdio(gpa, io, .{ .libraries = my_libraries });
//!
//! Or the editor names runners in `initializationOptions`:
//!
//!     { "runners": [ { "command": ["pckr"], "documents": ["**/package.sdn"] } ] }
//!
//! The server runs `pckr --sdn-describe <dir>` (see `sdn.runner`) and uses
//! the described schema and libraries for matching documents. It runs it
//! again when the runner's executable changes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const lsp = @import("lsp");
const types = lsp.types;
const offsets = lsp.offsets;
const sdn = @import("sdn");
const ide = sdn.ide;

const Server = @This();

gpa: Allocator,
io: std.Io,
transport: *lsp.Transport,
libraries: []const sdn.Module.Named,
schema: ?*const sdn.Type,
/// `types` and `lib`, for generating their library files.
builtins: struct { types: sdn.Module, lib: sdn.Module },
/// Open documents by URI. Keys and documents are owned.
documents: std.StringArrayHashMapUnmanaged(*ide.Document) = .empty,
encoding: offsets.Encoding = .@"utf-16",
/// Whether the client can watch files for us (`workspace/didChangeWatchedFiles`).
can_watch_files: bool = false,
/// Runners from the options and the editor's `initializationOptions`.
runners: std.ArrayList(Runner) = .empty,
/// Holds the runner configuration.
config_arena: std.heap.ArenaAllocator,
cache_dir: []const u8,
/// A problem with the editor's configuration, shown once initialized.
config_error: ?[]const u8 = null,

pub const Options = struct {
    /// Libraries documents can `use`. Must outlive the server.
    libraries: []const sdn.Module.Named = &.{},
    /// A schema for all documents. Their own schemas have no effect then.
    schema: ?*const sdn.Type = null,
    /// Runners, e.g. from the command line; editors can add more.
    runners: []const RunnerConfig = &.{},
    /// Where runner descriptions are written, e.g. `~/.cache/sdn`.
    cache_dir: []const u8 = ".sdn-cache",
};

pub const RunnerConfig = struct {
    /// The program and its arguments; `--sdn-describe <dir>` is appended.
    command: []const []const u8,
    /// Glob patterns of the documents it reads (`**/package.sdn`).
    documents: []const []const u8 = &.{"**"},
};

const Runner = struct {
    config: RunnerConfig,
    /// Where its description is written.
    dir: []const u8,
    /// The executable, watched for changes; null if it is looked up in PATH.
    executable: ?[]const u8,
    /// Holds `loaded` and `libraries`; replaced when the runner is
    /// described again (documents use them until then).
    arena: std.heap.ArenaAllocator,
    loaded: ?sdn.runner.Loaded = null,
    /// The server's libraries and the runner's, for its documents.
    libraries: []const sdn.Module.Named = &.{},
};

/// Runs the server until the client sends `exit`.
pub fn run(gpa: Allocator, io: std.Io, transport: *lsp.Transport, options: Options) !void {
    var server: Server = .{
        .gpa = gpa,
        .io = io,
        .transport = transport,
        .libraries = options.libraries,
        .schema = options.schema,
        .builtins = .{ .types = try sdn.createTypesLibrary(gpa), .lib = try sdn.libfile.createLibLibrary(gpa) },
        .config_arena = .init(gpa),
        .cache_dir = options.cache_dir,
    };
    defer server.deinit();
    for (options.runners) |config| try server.addRunner(config);
    try lsp.basic_server.run(io, gpa, transport, &server, std.log.err);
}

/// Runs the server over stdin/stdout.
pub fn runStdio(gpa: Allocator, io: std.Io, options: Options) !void {
    var read_buffer: [4096]u8 = undefined;
    var stdio: lsp.Transport.Stdio = .init(&read_buffer, .stdin(), .stdout());
    try run(gpa, io, &stdio.transport, options);
}

fn deinit(server: *Server) void {
    for (server.runners.items) |*r| r.arena.deinit();
    server.runners.deinit(server.gpa);
    server.config_arena.deinit();
    server.builtins.types.deinit(server.gpa);
    server.builtins.lib.deinit(server.gpa);
    for (server.documents.keys(), server.documents.values()) |uri, doc| {
        server.gpa.free(uri);
        doc.deinit();
    }
    server.documents.deinit(server.gpa);
}

// ---------------------------------------------------------------------------
// Lifecycle

pub fn initialize(server: *Server, _: Allocator, params: types.InitializeParams) types.InitializeResult {
    if (params.initializationOptions) |init_options| server.readInitOptions(init_options);
    if (params.capabilities.workspace) |workspace| if (workspace.didChangeWatchedFiles) |watched| {
        server.can_watch_files = watched.dynamicRegistration orelse false;
    };
    // Prefer UTF-8 positions if the client supports them.
    if (params.capabilities.general) |general| if (general.positionEncodings) |encodings| {
        for (encodings) |encoding| if (encoding == .@"utf-8") {
            server.encoding = .@"utf-8";
        };
    };

    const token_types = comptime blk: {
        var names: []const []const u8 = &.{};
        for (@typeInfo(ide.TokenType).@"enum".field_names) |name| names = names ++ .{name};
        break :blk names;
    };
    const token_modifiers = comptime blk: {
        var names: []const []const u8 = &.{};
        for (@typeInfo(ide.TokenModifier).@"enum".field_names) |name| names = names ++ .{name};
        break :blk names;
    };

    return .{
        .serverInfo = .{ .name = "sdn", .version = "0.0.1" },
        .capabilities = .{
            .positionEncoding = switch (server.encoding) {
                .@"utf-8" => .@"utf-8",
                else => .@"utf-16",
            },
            .textDocumentSync = .{ .text_document_sync_options = .{ .openClose = true, .change = .Full } },
            .documentFormattingProvider = .{ .bool = true },
            .hoverProvider = .{ .bool = true },
            .definitionProvider = .{ .bool = true },
            .completionProvider = .{ .triggerCharacters = &.{ ".", "$" } },
            .executeCommandProvider = .{ .commands = &.{library_source_command} },
            .semanticTokensProvider = .{ .semantic_tokens_options = .{
                .legend = .{ .tokenTypes = token_types, .tokenModifiers = token_modifiers },
                .full = .{ .bool = true },
            } },
        },
    };
}

/// Describes the runners, then asks the client to report changes of SDN
/// files and runner executables, so documents are re-checked when a schema
/// or library file they use changes on disk.
pub fn initialized(server: *Server, arena: Allocator, _: lsp.ParamsType("initialized")) !void {
    if (server.config_error) |message| try server.showMessage(arena, .Error, message);
    for (server.runners.items) |*r| try server.describeRunner(arena, r);
    if (!server.can_watch_files) return;
    const Watcher = struct { globPattern: []const u8 };
    var watchers: std.ArrayList(Watcher) = .empty;
    try watchers.append(arena, .{ .globPattern = "**/*.sdn" });
    for (server.runners.items) |r| if (r.executable) |path| try watchers.append(arena, .{ .globPattern = path });
    const Registration = struct {
        id: []const u8,
        method: []const u8,
        registerOptions: struct { watchers: []const Watcher },
    };
    try server.transport.writeRequest(
        server.io,
        arena,
        .{ .string = "sdn-watch-files" },
        "client/registerCapability",
        struct { registrations: []const Registration },
        .{ .registrations = &.{.{
            .id = "sdn-watch-files",
            .method = "workspace/didChangeWatchedFiles",
            .registerOptions = .{ .watchers = watchers.items },
        }} },
        .{},
    );
}

pub fn @"workspace/didChangeWatchedFiles"(server: *Server, arena: Allocator, params: lsp.ParamsType("workspace/didChangeWatchedFiles")) !void {
    for (params.changes) |change| {
        const path = try filePath(arena, change.uri) orelse continue;
        // A rebuilt runner describes itself again.
        for (server.runners.items) |*r| if (r.executable) |executable| {
            if (std.mem.eql(u8, executable, path)) try server.describeRunner(arena, r);
        };
        try server.refreshDependents(arena, path, null);
    }
}

// ---------------------------------------------------------------------------
// Runners

fn addRunner(server: *Server, config: RunnerConfig) !void {
    if (config.command.len == 0) return;
    const a = server.config_arena.allocator();
    const program = config.command[0];
    // A path is watched; a bare name is looked up in PATH by the system.
    const executable = if (std.mem.indexOfScalar(u8, program, '/') != null) try std.fs.path.resolveAlloc(a, &.{program}) else null;
    try server.runners.append(server.gpa, .{
        .config = config,
        .dir = try sdn.runner.descriptionDir(a, server.cache_dir, config.command),
        .executable = executable,
        .arena = .init(server.gpa),
    });
}

/// `initializationOptions`: `{ "runners": [ { "command": [...], "documents": [...] } ] }`.
fn readInitOptions(server: *Server, value: std.json.Value) void {
    const a = server.config_arena.allocator();
    const InitOptions = struct { runners: []const RunnerConfig = &.{} };
    const parsed = std.json.parseFromValueLeaky(InitOptions, a, value, .{ .ignore_unknown_fields = true }) catch |err| {
        server.config_error = std.fmt.allocPrint(a, "sdn: invalid initializationOptions ({t}); expected {{ runners: [ {{ command: [...], documents: [...] }} ] }}", .{err}) catch null;
        return;
    };
    for (parsed.runners) |config| server.addRunner(config) catch {
        server.config_error = "sdn: out of memory while reading the runners";
    };
}

/// Runs `<command> --sdn-describe <dir>` and loads the description. Then
/// the documents it reads are checked again.
fn describeRunner(server: *Server, arena: Allocator, r: *Runner) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, r.config.command);
    try argv.appendSlice(arena, &.{ sdn.runner.describe_option, r.dir });
    const result = std.process.run(arena, server.io, .{ .argv = argv.items }) catch |err| {
        return server.showMessage(arena, .Error, try std.fmt.allocPrint(arena, "sdn: cannot run the runner '{s}': {t}", .{ r.config.command[0], err }));
    };
    if (!result.term.success()) {
        return server.showMessage(arena, .Error, try std.fmt.allocPrint(arena, "sdn: the runner '{s}' failed: {s}", .{ r.config.command[0], std.mem.trim(u8, result.stderr, " \r\n") }));
    }
    // Loaded into a new arena: documents keep using the old description
    // until they are checked again below, or if loading fails.
    var new_arena: std.heap.ArenaAllocator = .init(server.gpa);
    var message: []const u8 = "";
    const loaded = sdn.runner.load(new_arena.allocator(), server.io, r.dir, server.libraries, &message) catch |err| {
        // `message` lives in `new_arena`: format it before freeing.
        defer new_arena.deinit();
        return server.showMessage(arena, .Error, try std.fmt.allocPrint(arena, "sdn: cannot load the description of '{s}': {s}", .{ r.config.command[0], if (message.len != 0) message else @errorName(err) }));
    };
    var old_arena = r.arena;
    defer old_arena.deinit();
    r.arena = new_arena;
    r.loaded = loaded;
    r.libraries = try std.mem.concat(r.arena.allocator(), sdn.Module.Named, &.{ server.libraries, loaded.libraries });
    // Its documents get the new schema and libraries.
    var matching: std.ArrayList(struct { []const u8, []const u8 }) = .empty;
    for (server.documents.keys(), server.documents.values()) |uri, doc| {
        const path = try filePath(arena, uri) orelse continue;
        if (server.runnerFor(path) != r and try server.runnerDescribing(arena, path) != r) continue;
        try matching.append(arena, .{ try arena.dupe(u8, uri), try arena.dupe(u8, doc.source) });
    }
    for (matching.items) |m| try server.setDocument(arena, m[0], m[1]);
}

/// The runner whose description contains the file `path` (its schema or a
/// library file): opened in the editor, it needs the runner's libraries.
fn runnerDescribing(server: *Server, arena: Allocator, path: []const u8) !?*Runner {
    const normalized = try std.fs.path.resolveAlloc(arena, &.{path});
    for (server.runners.items) |*r| {
        const loaded = r.loaded orelse continue;
        for (loaded.files) |file| {
            if (std.mem.eql(u8, try std.fs.path.resolveAlloc(arena, &.{file}), normalized)) return r;
        }
    }
    return null;
}

/// The first runner whose document patterns match `path`.
fn runnerFor(server: *Server, path: []const u8) ?*Runner {
    for (server.runners.items) |*r| {
        for (r.config.documents) |pattern| if (sdn.runner.matchesPath(pattern, path)) return r;
    }
    return null;
}

fn showMessage(server: *Server, arena: Allocator, kind: types.window.MessageType, message: []const u8) !void {
    try server.transport.writeNotification(server.io, arena, "window/showMessage", types.window.ShowMessageParams, .{ .type = kind, .message = message }, .{});
}

pub fn shutdown(_: *Server, _: Allocator, _: void) ?void {
    return null;
}

pub fn exit(_: *Server, _: Allocator, _: void) void {}

/// The server sends no requests, so there are no responses to handle.
pub fn onResponse(_: *Server, _: Allocator, _: lsp.JsonRPCMessage.Response) void {}

// ---------------------------------------------------------------------------
// Documents

pub fn @"textDocument/didOpen"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/didOpen")) !void {
    try server.setDocument(arena, params.textDocument.uri, params.textDocument.text);
    try server.refreshDependentsOf(arena, params.textDocument.uri);
}

pub fn @"textDocument/didChange"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/didChange")) !void {
    // Full sync: the last change has the whole text.
    if (params.contentChanges.len == 0) return;
    switch (params.contentChanges[params.contentChanges.len - 1]) {
        .text_document_content_change_whole_document => |change| try server.setDocument(arena, params.textDocument.uri, change.text),
        .text_document_content_change_partial => return error.InvalidParams,
    }
    // Documents using this one as schema or library see the unsaved text.
    try server.refreshDependentsOf(arena, params.textDocument.uri);
}

pub fn @"textDocument/didClose"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/didClose")) !void {
    const entry = server.documents.fetchSwapRemove(params.textDocument.uri) orelse return;
    server.gpa.free(entry.key);
    entry.value.deinit();
    try server.publishDiagnostics(arena, params.textDocument.uri, &.{});
    // Dependents read the file from disk again.
    try server.refreshDependentsOf(arena, params.textDocument.uri);
}

fn refreshDependentsOf(server: *Server, arena: Allocator, uri: []const u8) !void {
    const path = try filePath(arena, uri) orelse return;
    try server.refreshDependents(arena, path, uri);
}

/// Re-analyzes the open documents whose configuration names `path`
/// (except `skip`, the document that changed itself).
fn refreshDependents(server: *Server, arena: Allocator, path: []const u8, skip: ?[]const u8) !void {
    const normalized = try std.fs.path.resolveAlloc(arena, &.{path});
    var dependents: std.ArrayList(struct { []const u8, []const u8 }) = .empty;
    for (server.documents.keys(), server.documents.values()) |uri, doc| {
        if (skip != null and std.mem.eql(u8, uri, skip.?)) continue;
        for (doc.dependencies) |dependency| {
            if (!std.mem.eql(u8, dependency, normalized)) continue;
            // Copy: the document is replaced while being re-analyzed.
            try dependents.append(arena, .{ try arena.dupe(u8, uri), try arena.dupe(u8, doc.source) });
            break;
        }
    }
    for (dependents.items) |dependent| try server.setDocument(arena, dependent[0], dependent[1]);
}

/// Reads files for `std.schema` and `std.library`: the editor's text of open documents
/// (also unsaved changes), else the file on disk.
fn readFile(context: ?*anyopaque, arena: Allocator, path: []const u8) anyerror![:0]const u8 {
    const server: *Server = @ptrCast(@alignCast(context.?));
    const normalized = try std.fs.path.resolveAlloc(arena, &.{path});
    for (server.documents.keys(), server.documents.values()) |uri, doc| {
        const doc_path = try filePath(arena, uri) orelse continue;
        if (std.mem.eql(u8, try std.fs.path.resolveAlloc(arena, &.{doc_path}), normalized)) {
            // A copy, since the other document may be replaced later.
            return arena.dupeSentinel(u8, doc.source, 0);
        }
    }
    return std.Io.Dir.cwd().readFileAllocOptions(server.io, path, arena, .unlimited, .of(u8), 0);
}

fn setDocument(server: *Server, arena: Allocator, uri: []const u8, text: []const u8) !void {
    // Paths in `std.schema` and `std.library` are relative to the document's directory.
    const path = try filePath(arena, uri);
    const base_dir = if (path) |p| std.fs.path.dirname(p) orelse "." else ".";
    // A runner's schema and libraries count like the program's.
    var libraries = server.libraries;
    var schema = server.schema;
    if (path) |p| {
        if (server.runnerFor(p)) |r| if (r.loaded) |loaded| {
            libraries = r.libraries;
            if (loaded.schema) |s| schema = s;
        };
        // The runner's own schema and library files see its libraries
        // (`use fs` in its schema), but aren't checked against its schema.
        if (try server.runnerDescribing(arena, p)) |r| libraries = r.libraries;
    }
    const doc = try ide.Document.init(server.gpa, text, .{
        .libraries = libraries,
        .schema = schema,
        .files = .{ .context = server, .read = readFile },
        .base_dir = base_dir,
        .builtins_by_use = true,
    });
    errdefer doc.deinit();
    const entry = try server.documents.getOrPut(server.gpa, uri);
    if (entry.found_existing) {
        entry.value_ptr.*.deinit();
    } else {
        entry.key_ptr.* = server.gpa.dupe(u8, uri) catch |err| {
            _ = server.documents.swapRemove(uri);
            return err;
        };
    }
    entry.value_ptr.* = doc;

    const found = try doc.diagnostics(arena);
    const diagnostics = try arena.alloc(types.Diagnostic, found.len);
    for (found, diagnostics) |d, *out| out.* = .{
        .range = server.range(doc, d.loc),
        .severity = switch (d.severity) {
            .@"error" => .Error,
            .warning => .Warning,
        },
        .source = "sdn",
        .message = .{ .string = d.message },
    };
    try server.publishDiagnostics(arena, uri, diagnostics);
}

/// The path of a `file://` URI, percent-decoded.
fn filePath(arena: Allocator, uri: []const u8) Allocator.Error!?[]const u8 {
    if (!std.mem.startsWith(u8, uri, "file://")) return null;
    const encoded = uri["file://".len..];
    var path: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < encoded.len) : (i += 1) {
        if (encoded[i] == '%' and i + 2 < encoded.len) {
            if (std.fmt.parseInt(u8, encoded[i + 1 .. i + 3], 16)) |byte| {
                try path.append(arena, byte);
                i += 2;
                continue;
            } else |_| {}
        }
        try path.append(arena, encoded[i]);
    }
    return path.items;
}

fn publishDiagnostics(server: *Server, arena: Allocator, uri: []const u8, diagnostics: []const types.Diagnostic) !void {
    try server.transport.writeNotification(
        server.io,
        arena,
        "textDocument/publishDiagnostics",
        types.publish_diagnostics.Params,
        .{ .uri = uri, .diagnostics = diagnostics },
        .{ .emit_null_optional_fields = false },
    );
}

fn range(server: *const Server, doc: *const ide.Document, loc: ide.Loc) types.Range {
    return offsets.locToRange(doc.source, .{ .start = loc.start, .end = loc.end }, server.encoding);
}

fn offsetOf(server: *const Server, doc: *const ide.Document, position: types.Position) usize {
    return offsets.positionToIndex(doc.source, position, server.encoding);
}

// ---------------------------------------------------------------------------
// Features

pub fn @"textDocument/formatting"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/formatting")) !?[]const types.TextEdit {
    const doc = server.documents.get(params.textDocument.uri) orelse return null;
    var report: sdn.render.Report = .{};
    const formatted = sdn.render.format(arena, doc.tree, &report) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Nothing to do: the errors are already shown as diagnostics, and a
        // comment that can't be kept means we don't touch the file.
        error.HasSyntaxErrors, error.CommentLost, error.ChangedMeaning => return null,
    };
    if (std.mem.eql(u8, formatted, doc.source)) return &.{};
    const edits = try arena.alloc(types.TextEdit, 1);
    edits[0] = .{ .range = server.range(doc, .{ .start = 0, .end = doc.source.len }), .newText = formatted };
    return edits;
}

pub fn @"textDocument/semanticTokens/full"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/semanticTokens/full")) !lsp.ResultType("textDocument/semanticTokens/full") {
    const doc = server.documents.get(params.textDocument.uri) orelse return null;
    const tokens = try doc.semanticTokens(arena);

    // Each token is 5 numbers: line delta, start delta, length, type, modifiers.
    var data: std.ArrayList(u32) = .empty;
    var prev: types.Position = .{ .line = 0, .character = 0 };
    var prev_index: usize = 0;
    var position: types.Position = .{ .line = 0, .character = 0 };
    for (tokens) |token| {
        if (token.loc.end <= token.loc.start or token.loc.start < prev_index) continue;
        position = offsets.advancePosition(doc.source, position, prev_index, token.loc.start, server.encoding);
        prev_index = token.loc.start;
        const length = offsets.locLength(doc.source, .{ .start = token.loc.start, .end = token.loc.end }, server.encoding);
        try data.appendSlice(arena, &.{
            position.line - prev.line,
            if (position.line == prev.line) position.character - prev.character else position.character,
            @intCast(length),
            @backingInt(token.type),
            token.modifiers,
        });
        prev = position;
    }
    return .{ .data = data.items };
}

pub fn @"textDocument/hover"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/hover")) !?types.Hover {
    const doc = server.documents.get(params.textDocument.uri) orelse return null;
    const text = try doc.hover(arena, server.offsetOf(doc, params.position)) orelse return null;
    return .{ .contents = .{ .markup_content = .{ .kind = .markdown, .value = text } } };
}

pub fn @"textDocument/definition"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/definition")) !lsp.ResultType("textDocument/definition") {
    const doc = server.documents.get(params.textDocument.uri) orelse return null;
    const target = try doc.definition(arena, server.offsetOf(doc, params.position)) orelse return null;
    const location: types.Location = switch (target) {
        .local => |loc| .{ .uri = params.textDocument.uri, .range = server.range(doc, loc) },
        .file => |file| .{
            .uri = try fileUri(arena, file.path),
            .range = if (file.location) |l| libraryRange(l) else .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } },
        },
        // Libraries without a file are shown as generated text.
        .generated => |g| blk: {
            const generated = try server.generateLibrary(arena, g.library) orelse return null;
            const position = generated.find(g.member);
            break :blk .{
                .uri = try std.fmt.allocPrint(arena, "{s}{s}.sdn", .{ library_scheme, g.library }),
                .range = if (position) |p| libraryRange(.{ .line = p.line, .column = p.column, .end_column = p.end_column }) else .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } },
            };
        },
    };
    return .{ .definition = .{ .location = location } };
}

/// URIs of generated library files: `sdn-lib:///std.sdn`.
pub const library_scheme = "sdn-lib:///";

/// The command editors run to get the text of a `sdn-lib:///` URI.
pub const library_source_command = "sdn.librarySource";

fn libraryRange(l: sdn.Module.Location) types.Range {
    // Columns are in bytes; library names are almost always ASCII.
    return .{ .start = .{ .line = l.line, .character = l.column }, .end = .{ .line = l.line, .character = l.end_column } };
}

fn fileUri(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var uri: std.ArrayList(u8) = .empty;
    try uri.appendSlice(arena, "file://");
    for (path) |c| switch (c) {
        ' ', '%', '#', '?' => try uri.print(arena, "%{X:0>2}", .{c}),
        else => try uri.append(arena, c),
    };
    return uri.items;
}

/// The libraries generated files can be made of: the program's and the
/// builtins of schema and library files.
fn generateLibrary(server: *Server, arena: Allocator, name: []const u8) !?sdn.libgen.Result {
    const lib = for (server.libraries) |named| {
        if (std.mem.eql(u8, named.name, name)) break named.module;
    } else if (std.mem.eql(u8, name, "types"))
        &server.builtins.types
    else if (std.mem.eql(u8, name, "lib"))
        &server.builtins.lib
    else
        return null;
    return try sdn.libgen.generate(arena, name, lib);
}

pub fn @"workspace/executeCommand"(server: *Server, arena: Allocator, params: lsp.ParamsType("workspace/executeCommand")) !lsp.ResultType("workspace/executeCommand") {
    if (!std.mem.eql(u8, params.command, library_source_command)) return error.InvalidParams;
    const args = params.arguments orelse return error.InvalidParams;
    if (args.len != 1 or args[0] != .string) return error.InvalidParams;
    const uri = args[0].string;
    if (!std.mem.startsWith(u8, uri, library_scheme) or !std.mem.endsWith(u8, uri, ".sdn")) return error.InvalidParams;
    const name = uri[library_scheme.len .. uri.len - ".sdn".len];
    const generated = try server.generateLibrary(arena, name) orelse return error.InvalidParams;
    return .{ .string = generated.text };
}

pub fn @"textDocument/completion"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/completion")) !lsp.ResultType("textDocument/completion") {
    const doc = server.documents.get(params.textDocument.uri) orelse return null;
    const found = try doc.completions(arena, server.offsetOf(doc, params.position));
    const items = try arena.alloc(types.completion.Item, found.len);
    for (found, items) |c, *item| item.* = .{
        .label = c.label,
        .kind = switch (c.kind) {
            .field => .Field,
            .variable => .Variable,
            .module => .Module,
            .function => .Function,
            .unit => .Unit,
            .constant => .Constant,
            .keyword => .Keyword,
            .enum_member => .EnumMember,
        },
        .insertText = c.insert_text,
        .insertTextFormat = if (c.snippet) .Snippet else null,
        .filterText = c.filter_text,
        .textEdit = if (c.replace) |r| .{ .text_edit = .{ .range = server.range(doc, r), .newText = c.insert_text orelse c.label } } else null,
        .additionalTextEdits = if (c.import) |import| blk: {
            const edits = try arena.alloc(types.TextEdit, 1);
            edits[0] = .{ .range = server.range(doc, .{ .start = import.offset, .end = import.offset }), .newText = import.text };
            break :blk edits;
        } else null,
        .detail = if (c.detail.len != 0) c.detail else null,
        .documentation = if (c.documentation.len != 0) .{ .markup_content = .{ .kind = .markdown, .value = c.documentation } } else null,
    };
    return .{ .completion_items = items };
}

test {
    std.testing.refAllDecls(@This());
}
