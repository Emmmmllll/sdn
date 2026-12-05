//! The SDN language server, built on zigtools' lsp_kit.
//!
//! The editor features themselves live in `sdn.ide`; this file translates
//! between LSP messages and byte offsets.
//!
//! Host programs can start the server with their own libraries:
//!
//!     try sdn_lsp.runStdio(gpa, io, .{ .libraries = my_libraries });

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
libraries: []const sdn.Library.Named,
schema: ?*const sdn.Type,
files: sdn.analysis.DiskFiles,
/// Open documents by URI. Keys and documents are owned.
documents: std.StringArrayHashMapUnmanaged(*ide.Document) = .empty,
encoding: offsets.Encoding = .@"utf-16",

pub const Options = struct {
    /// Libraries documents can `use`. Must outlive the server.
    libraries: []const sdn.Library.Named = &.{},
    /// A schema for all documents. Their own schemas have no effect then.
    schema: ?*const sdn.Type = null,
};

/// Runs the server until the client sends `exit`.
pub fn run(gpa: Allocator, io: std.Io, transport: *lsp.Transport, options: Options) !void {
    var server: Server = .{
        .gpa = gpa,
        .io = io,
        .transport = transport,
        .libraries = options.libraries,
        .schema = options.schema,
        .files = .{ .io = io },
    };
    defer server.deinit();
    try lsp.basic_server.run(io, gpa, transport, &server, std.log.err);
}

/// Runs the server over stdin/stdout.
pub fn runStdio(gpa: Allocator, io: std.Io, options: Options) !void {
    var read_buffer: [4096]u8 = undefined;
    var stdio: lsp.Transport.Stdio = .init(&read_buffer, .stdin(), .stdout());
    try run(gpa, io, &stdio.transport, options);
}

fn deinit(server: *Server) void {
    for (server.documents.keys(), server.documents.values()) |uri, doc| {
        server.gpa.free(uri);
        doc.deinit();
    }
    server.documents.deinit(server.gpa);
}

// ---------------------------------------------------------------------------
// Lifecycle

pub fn initialize(server: *Server, _: Allocator, params: types.InitializeParams) types.InitializeResult {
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
            .semanticTokensProvider = .{ .semantic_tokens_options = .{
                .legend = .{ .tokenTypes = token_types, .tokenModifiers = token_modifiers },
                .full = .{ .bool = true },
            } },
        },
    };
}

pub fn initialized(_: *Server, _: Allocator, _: lsp.ParamsType("initialized")) void {}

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
}

pub fn @"textDocument/didChange"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/didChange")) !void {
    // Full sync: the last change has the whole text.
    if (params.contentChanges.len == 0) return;
    switch (params.contentChanges[params.contentChanges.len - 1]) {
        .text_document_content_change_whole_document => |change| try server.setDocument(arena, params.textDocument.uri, change.text),
        .text_document_content_change_partial => return error.InvalidParams,
    }
}

pub fn @"textDocument/didClose"(server: *Server, arena: Allocator, params: lsp.ParamsType("textDocument/didClose")) !void {
    const entry = server.documents.fetchSwapRemove(params.textDocument.uri) orelse return;
    server.gpa.free(entry.key);
    entry.value.deinit();
    try server.publishDiagnostics(arena, params.textDocument.uri, &.{});
}

fn setDocument(server: *Server, arena: Allocator, uri: []const u8, text: []const u8) !void {
    // Paths in `std.config` are relative to the document's directory.
    const base_dir = if (try filePath(arena, uri)) |path| std.fs.path.dirname(path) orelse "." else ".";
    const doc = try ide.Document.init(server.gpa, text, .{
        .libraries = server.libraries,
        .schema = server.schema,
        .files = server.files.files(),
        .base_dir = base_dir,
        .io = server.io,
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

pub fn @"textDocument/definition"(server: *Server, _: Allocator, params: lsp.ParamsType("textDocument/definition")) !lsp.ResultType("textDocument/definition") {
    const doc = server.documents.get(params.textDocument.uri) orelse return null;
    const loc = doc.definition(server.offsetOf(doc, params.position)) orelse return null;
    return .{ .definition = .{ .location = .{ .uri = params.textDocument.uri, .range = server.range(doc, loc) } } };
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
        .detail = if (c.detail.len != 0) c.detail else null,
        .documentation = if (c.documentation.len != 0) .{ .markup_content = .{ .kind = .markdown, .value = c.documentation } } else null,
    };
    return .{ .completion_items = items };
}

test {
    std.testing.refAllDecls(@This());
}
