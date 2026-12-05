//! Editor features on byte offsets: diagnostics, semantic tokens, hover,
//! go to definition and completion. The language server (src/lsp) turns
//! these into LSP messages; this file has no LSP dependency.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Token = @import("Tokenizer.zig").Token;
const Sema = @import("Sema.zig");
const Eval = @import("Eval.zig");
const Library = @import("Library.zig");
const Value = @import("Value.zig").Value;
const Type = @import("Value.zig").Type;
const schema = @import("schema.zig");
const analysis = @import("analysis.zig");

/// A byte range in the source.
pub const Loc = struct {
    start: usize,
    end: usize,
};

pub const Diagnostic = struct {
    loc: Loc,
    severity: enum { @"error", warning },
    message: []const u8,
};

/// The semantic token types, in legend order.
pub const TokenType = enum { namespace, type, enumMember, property, variable, function, keyword, string, number, operator, comment };
/// The semantic token modifiers, in legend order (bit index).
pub const TokenModifier = enum { declaration, documentation };

pub const SemanticToken = struct {
    loc: Loc,
    type: TokenType,
    /// Bit set of `TokenModifier`.
    modifiers: u32 = 0,
};

pub const Completion = struct {
    label: []const u8,
    kind: Kind,
    detail: []const u8 = "",
    documentation: []const u8 = "",
    /// What to insert, if not the label.
    insert_text: ?[]const u8 = null,

    pub const Kind = enum { field, variable, module, function, unit, constant, keyword, enum_member };
};

pub const Options = analysis.Options;

/// A parsed, resolved and (if possible) evaluated document. Owns its memory.
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    source: [:0]const u8,
    tree: *const Ast,
    sema: *const Sema,
    /// Null if the document has syntax errors.
    result: ?Eval.Result,
    libraries: []const Library.Named,
    /// The schema the document is checked against, if any.
    schema: ?*const Type = null,
    /// Problems with what `std.config` names.
    config_errors: []const analysis.Message = &.{},
    /// Problems found by checking the document against its schema.
    schema_issues: []const schema.Issue = &.{},
    /// The parent of each node reachable from the root.
    parents: []Node.Index,
    /// For each token, the node it names (0 for none): field and `use`
    /// names, identifiers, field accesses, units and enum literals.
    token_nodes: []Node.Index,

    /// Analyzes `text` (see `analysis.zig`). Libraries must outlive the document.
    pub fn init(gpa: Allocator, text: []const u8, options: Options) Allocator.Error!*Document {
        const doc = try gpa.create(Document);
        errdefer gpa.destroy(doc);
        doc.* = .{
            .arena = .init(gpa),
            .source = undefined,
            .tree = undefined,
            .sema = undefined,
            .result = null,
            .libraries = options.libraries,
            .token_nodes = undefined,
            .parents = undefined,
        };
        errdefer doc.arena.deinit();
        const a = doc.arena.allocator();

        doc.source = try a.dupeSentinel(u8, text, 0);
        // Evaluates even with name errors, so hover still shows values for
        // the rest of the document, and keeps the configured schema while
        // the document doesn't parse.
        const result = try analysis.analyze(a, doc.source, options);
        doc.tree = result.tree;
        doc.sema = result.sema;
        doc.result = result.result;
        doc.libraries = result.libraries;
        doc.schema = result.schema;
        doc.config_errors = result.config_errors;
        doc.schema_issues = result.schema_issues;

        doc.parents = try a.alloc(Node.Index, doc.tree.nodes.len);
        @memset(doc.parents, no_parent);
        doc.parents[0] = 0;
        doc.setParents(0);

        doc.token_nodes = try a.alloc(Node.Index, doc.tree.tokens.len);
        @memset(doc.token_nodes, 0);
        const tags = doc.tree.nodes.items(.tag);
        const main_tokens = doc.tree.nodes.items(.main_token);
        const datas = doc.tree.nodes.items(.data);
        for (tags, main_tokens, datas, 0..) |node_tag, main, d, i| {
            const node: Node.Index = @intCast(i);
            switch (node_tag) {
                .field, .identifier => doc.token_nodes[main] = node,
                .use, .unit_literal, .enum_literal => doc.token_nodes[main + 1] = node,
                .field_access => doc.token_nodes[d.rhs] = node,
                else => {},
            }
        }
        return doc;
    }

    const no_parent = std.math.maxInt(Node.Index);

    fn setParents(doc: *Document, node: Node.Index) void {
        var it = doc.tree.children(node);
        while (it.next()) |child| {
            doc.parents[child] = node;
            doc.setParents(child);
        }
    }

    pub fn deinit(doc: *Document) void {
        const gpa = doc.arena.child_allocator;
        doc.arena.deinit();
        gpa.destroy(doc);
    }

    // -- Helpers ----------------------------------------------------------------

    fn tokenLoc(doc: *const Document, token: TokenIndex) Loc {
        return .{ .start = doc.tree.tokens.items(.start)[token], .end = doc.tree.tokens.items(.end)[token] };
    }

    fn tag(doc: *const Document, node: Node.Index) Node.Tag {
        return doc.tree.nodes.items(.tag)[node];
    }

    fn mainToken(doc: *const Document, node: Node.Index) TokenIndex {
        return doc.tree.nodes.items(.main_token)[node];
    }

    fn data(doc: *const Document, node: Node.Index) Node.Data {
        return doc.tree.nodes.items(.data)[node];
    }

    /// The token whose range contains `offset` (the end counts, so a cursor
    /// right after a name finds the name).
    fn tokenAt(doc: *const Document, offset: usize) ?TokenIndex {
        const starts = doc.tree.tokens.items(.start);
        const ends = doc.tree.tokens.items(.end);
        var best: ?TokenIndex = null;
        for (starts, ends, 0..) |start, end, i| {
            if (start > offset) break;
            if (offset <= end and end > start) best = @intCast(i);
        }
        return best;
    }

    /// The name token of a `field` or `use` node.
    fn declName(doc: *const Document, decl: Node.Index) TokenIndex {
        return if (doc.tag(decl) == .use) doc.mainToken(decl) + 1 else doc.mainToken(decl);
    }

    fn findLibrary(doc: *const Document, name: []const u8) ?*const Library {
        for (doc.libraries) |lib| if (std.mem.eql(u8, lib.name, name)) return lib.library;
        return null;
    }

    // -- Schema positions ---------------------------------------------------------

    /// The type `node` (a field, object, list element or value) is expected
    /// to have: from the schema, or from the parameter of the function the
    /// surrounding object is passed to (`lib.function{ ... }`).
    fn expectedType(doc: *const Document, arena: Allocator, node: Node.Index) Allocator.Error!?*const Type {
        var reversed: std.ArrayList(Ast.PathSegment) = .empty;
        var n = node;
        const base: *const Type = while (true) {
            if (n == 0) break doc.schema orelse return null;
            const parent = doc.parents[n];
            if (parent == no_parent) return null;
            switch (doc.tag(n)) {
                .field => {
                    try reversed.append(arena, .{ .field = doc.tree.identifierName(doc.mainToken(n)) });
                    // Fields sit in objects or the root; anything else isn't data.
                    if (doc.tag(parent) != .object and doc.tag(parent) != .root) return null;
                },
                else => switch (doc.tag(parent)) {
                    // The value of a field: the field adds the name.
                    .field, .root, .root_list => {},
                    .list => {
                        const index = std.mem.indexOfScalar(Node.Index, doc.tree.containerItems(parent), n).?;
                        try reversed.append(arena, .{ .index = index });
                    },
                    .call_object => {
                        if (doc.data(parent).rhs != n) return null;
                        break doc.paramType(doc.data(parent).lhs, 0) orelse return null;
                    },
                    .call => {
                        const call = doc.tree.extraData(doc.data(parent).rhs, Node.Call);
                        const args = doc.tree.extraRange(call.args_start, call.args_end);
                        const index = std.mem.indexOfScalar(Node.Index, args, n) orelse return null;
                        break doc.paramType(doc.data(parent).lhs, index) orelse return null;
                    },
                    else => return null,
                },
            }
            n = parent;
        };
        std.mem.reverse(Ast.PathSegment, reversed.items);
        return typeAt(base, reversed.items);
    }

    /// The type of parameter `index` of the function `callee` names.
    fn paramType(doc: *const Document, callee: Node.Index, index: usize) ?*const Type {
        const function = doc.calleeFunction(callee) orelse return null;
        const params = function.params orelse return null;
        return if (index < params.len) params[index] else null;
    }

    fn calleeFunction(doc: *const Document, callee: Node.Index) ?*const @import("Value.zig").Function {
        const value: Value = switch (doc.sema.targets[callee]) {
            .member => |m| m.value,
            .library => |lib| .{ .library = lib },
            .field, .use => |decl| blk: {
                const result = doc.result orelse return null;
                break :blk result.declValue(decl) orelse return null;
            },
            .none => return null,
        };
        const resolved = value.resolved();
        return if (resolved == .function) resolved.function else null;
    }

    /// The type at `path` below `base`.
    fn typeAt(base: *const Type, path: []const Ast.PathSegment) ?*const Type {
        var t = base;
        for (path) |segment| {
            t = unwrapOptional(t);
            t = switch (segment) {
                .field => |name| switch (t.kind) {
                    .@"struct", .@"union" => |fields| for (fields) |f| {
                        if (std.mem.eql(u8, f.name, name)) break f.type;
                    } else return null,
                    else => return null,
                },
                .index => switch (t.kind) {
                    .list => |element| element,
                    else => return null,
                },
            };
        }
        return t;
    }

    fn unwrapOptional(t: *const Type) *const Type {
        return switch (t.kind) {
            .optional => |inner| inner,
            else => t,
        };
    }

    /// The fields an object of this type can have.
    fn fieldsOf(t: *const Type) ?[]const Type.Field {
        return switch (unwrapOptional(t).kind) {
            .@"struct", .@"union" => |fields| fields,
            else => null,
        };
    }

    /// The expected field (name, type, doc) that `field_node` fills in.
    fn schemaField(doc: *const Document, arena: Allocator, field_node: Node.Index) Allocator.Error!?Type.Field {
        const container = doc.parents[field_node];
        if (container == no_parent) return null;
        const fields = fieldsOf(try doc.expectedType(arena, container) orelse return null) orelse return null;
        const name = doc.tree.identifierName(doc.mainToken(field_node));
        for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f;
        return null;
    }

    /// The innermost object around `offset`, or the root (0).
    fn containerAt(doc: *const Document, offset: usize) Node.Index {
        var best: Node.Index = 0;
        var best_size: usize = std.math.maxInt(usize);
        for (doc.tree.nodes.items(.tag), 0..) |t, i| {
            const node: Node.Index = @intCast(i);
            if (t != .object or doc.parents[node] == no_parent) continue;
            const close = doc.tree.extraData(doc.data(node).lhs, Node.Container).close;
            const start = doc.tokenLoc(doc.mainToken(node)).end;
            const end = doc.tokenLoc(close).start;
            if (offset >= start and offset <= end and end - start < best_size) {
                best = node;
                best_size = end - start;
            }
        }
        return best;
    }

    // -- Diagnostics --------------------------------------------------------------

    pub fn diagnostics(doc: *const Document, arena: Allocator) Allocator.Error![]const Diagnostic {
        var list: std.ArrayList(Diagnostic) = .empty;
        for (doc.tree.errors) |err| {
            var w: std.Io.Writer.Allocating = .init(arena);
            doc.tree.renderError(err, &w.writer) catch return error.OutOfMemory;
            try list.append(arena, .{ .loc = doc.tokenLoc(err.token), .severity = .@"error", .message = w.written() });
        }
        for (doc.sema.errors) |err| {
            var w: std.Io.Writer.Allocating = .init(arena);
            doc.sema.renderError(err, &w.writer) catch return error.OutOfMemory;
            try list.append(arena, .{ .loc = doc.tokenLoc(err.token), .severity = .@"error", .message = w.written() });
        }
        if (doc.result) |result| for (result.errors) |err| {
            // Unresolved names fail again when evaluated; Sema already said so.
            const duplicate = for (doc.sema.errors) |sema_err| {
                if (sema_err.token == err.token) break true;
            } else false;
            if (!duplicate) try list.append(arena, .{ .loc = doc.tokenLoc(err.token), .severity = .@"error", .message = err.message });
        };

        for (doc.config_errors) |err| {
            try list.append(arena, .{ .loc = doc.tokenLoc(err.token), .severity = .@"error", .message = err.text });
        }
        for (doc.schema_issues) |issue| {
            const loc: Loc = if (doc.tree.locatePath(issue.path)) |token| doc.tokenLoc(token) else .{ .start = 0, .end = 0 };
            var w: std.Io.Writer.Allocating = .init(arena);
            if (issue.path.len != 0) {
                Ast.formatPath(issue.path, &w.writer) catch return error.OutOfMemory;
                w.writer.writeAll(": ") catch return error.OutOfMemory;
            }
            w.writer.writeAll(issue.message) catch return error.OutOfMemory;
            try list.append(arena, .{ .loc = loc, .severity = .@"error", .message = w.written() });
        }

        // A `#` that ends a reference right before the end of the string
        // does nothing.
        var it = doc.refEnds();
        while (it.next()) |hash| {
            const next = hash.token + 1;
            switch (doc.tree.tokenTag(next)) {
                .string_end, .multiline_string_end => if (doc.tokenLoc(next).start == hash.offset + 1) {
                    try list.append(arena, .{
                        .loc = .{ .start = hash.offset, .end = hash.offset + 1 },
                        .severity = .warning,
                        .message = "this '#' only ends the reference and is dropped; write '##' for a literal '#'",
                    });
                },
                else => {},
            }
        }
        return list.items;
    }

    /// The `#` characters that end references.
    const RefEnds = struct {
        doc: *const Document,
        node: usize = 0,

        const Hash = struct {
            /// The last token of the reference path.
            token: TokenIndex,
            offset: usize,
        };

        fn next(it: *RefEnds) ?Hash {
            const doc = it.doc;
            while (it.node < doc.tree.nodes.len) {
                const node: Node.Index = @intCast(it.node);
                it.node += 1;
                if (doc.tag(node) != .string_ref) continue;
                const last = doc.tree.lastToken(doc.data(node).lhs);
                const end = doc.tokenLoc(last).end;
                if (end < doc.source.len and doc.source[end] == '#') return .{ .token = last, .offset = end };
            }
            return null;
        }
    };

    fn refEnds(doc: *const Document) RefEnds {
        return .{ .doc = doc };
    }

    // -- Semantic tokens ----------------------------------------------------------

    /// Semantic tokens in source order.
    pub fn semanticTokens(doc: *const Document, arena: Allocator) Allocator.Error![]const SemanticToken {
        var list: std.ArrayList(SemanticToken) = .empty;
        const tags = doc.tree.tokens.items(.tag);
        const doc_bit = @as(u32, 1) << @backingInt(TokenModifier.documentation);

        for (tags, 0..) |token_tag, i| {
            const t: TokenIndex = @intCast(i);
            const token_type: ?TokenType = switch (token_tag) {
                .keyword_use, .keyword_if, .keyword_else, .keyword_switch, .keyword_and, .keyword_or, .keyword_orelse, .keyword_true, .keyword_false, .keyword_null => .keyword,
                .number_literal => .number,
                .string_start, .string_end, .string_text, .multiline_string_start, .raw_string_line => .string,
                .string_ref => .operator,
                .container_doc_comment, .doc_comment => {
                    try list.append(arena, .{ .loc = doc.tokenLoc(t), .type = .comment, .modifiers = doc_bit });
                    continue;
                },
                .plus, .minus, .asterisk, .slash, .percent, .bang, .equal_equal, .bang_equal, .angle_bracket_left, .angle_bracket_left_equal, .angle_bracket_right, .angle_bracket_right_equal, .fat_arrow => .operator,
                .period => if (t + 1 < tags.len and doc.token_nodes[t + 1] != 0 and doc.tag(doc.token_nodes[t + 1]) == .enum_literal) .enumMember else null,
                .identifier => {
                    if (doc.classify(t)) |c| try list.append(arena, .{ .loc = doc.tokenLoc(t), .type = c.type, .modifiers = c.modifiers });
                    continue;
                },
                else => null,
            };
            if (token_type) |tt| {
                const loc = doc.tokenLoc(t);
                if (loc.end > loc.start) try list.append(arena, .{ .loc = loc, .type = tt });
            }
        }

        // `#` that ends a reference.
        var it = doc.refEnds();
        while (it.next()) |hash| try list.append(arena, .{ .loc = .{ .start = hash.offset, .end = hash.offset + 1 }, .type = .operator });

        // Plain comments live between tokens.
        const starts = doc.tree.tokens.items(.start);
        const ends = doc.tree.tokens.items(.end);
        var pos: usize = 0;
        for (starts, ends) |start, end| {
            var i = pos;
            while (i + 1 < start) : (i += 1) {
                if (doc.source[i] == '/' and doc.source[i + 1] == '/') {
                    const line_end = std.mem.indexOfScalarPos(u8, doc.source, i, '\n') orelse doc.source.len;
                    try list.append(arena, .{ .loc = .{ .start = i, .end = line_end }, .type = .comment });
                    i = line_end;
                }
            }
            pos = end;
        }

        std.mem.sort(SemanticToken, list.items, {}, struct {
            fn lessThan(_: void, a: SemanticToken, b: SemanticToken) bool {
                return a.loc.start < b.loc.start;
            }
        }.lessThan);
        return list.items;
    }

    const Classified = struct { type: TokenType, modifiers: u32 = 0 };

    fn classify(doc: *const Document, token: TokenIndex) ?Classified {
        const decl_bit = @as(u32, 1) << @backingInt(TokenModifier.declaration);
        const node = doc.token_nodes[token];
        if (node == 0) return null;
        return switch (doc.tag(node)) {
            .field => .{ .type = .property, .modifiers = decl_bit },
            .use => .{ .type = doc.useType(node), .modifiers = decl_bit },
            .unit_literal => .{ .type = .type },
            .enum_literal => .{ .type = .enumMember },
            .identifier, .field_access => switch (doc.sema.targets[node]) {
                .field => .{ .type = .property },
                .use => |use| .{ .type = doc.useType(use) },
                .member => |m| .{ .type = valueType(m.value) },
                .library => .{ .type = .namespace },
                .none => .{ .type = if (doc.tag(node) == .field_access) .property else .variable },
            },
            else => null,
        };
    }

    /// How a `use` binding is highlighted: by its value where known.
    fn useType(doc: *const Document, use: Node.Index) TokenType {
        if (doc.data(use).lhs == 0) return .namespace;
        if (doc.result) |result| if (result.declValue(use)) |value| return valueType(value);
        return .variable;
    }

    fn valueType(value: Value) TokenType {
        return switch (value) {
            .function => .function,
            .library => .namespace,
            .unit => .type,
            else => .property,
        };
    }

    // -- Hover ------------------------------------------------------------------

    /// Markdown describing the name at `offset`.
    pub fn hover(doc: *const Document, arena: Allocator, offset: usize) Allocator.Error!?[]const u8 {
        const token = doc.tokenAt(offset) orelse return null;
        const node = doc.token_nodes[token];
        if (node == 0) return null;
        return switch (doc.tag(node)) {
            .field, .use => try doc.describeDecl(arena, node),
            .identifier, .field_access, .unit_literal => switch (doc.sema.targets[node]) {
                .field, .use => |decl| try doc.describeDecl(arena, decl),
                .member => |m| try describeMember(arena, doc.tree.identifierName(token), m),
                .library => |lib| try std.fmt.allocPrint(arena, "library\n\n{s}", .{lib.doc}),
                .none => null,
            },
            else => null,
        };
    }

    fn describeDecl(doc: *const Document, arena: Allocator, decl: Node.Index) Allocator.Error![]const u8 {
        var w: std.Io.Writer.Allocating = .init(arena);
        const out = &w.writer;
        const name = doc.tree.tokenSlice(doc.declName(decl));
        const is_use = doc.tag(decl) == .use;
        out.print("```sdn\n{s}{s}", .{ if (is_use) "use " else "", name }) catch return error.OutOfMemory;
        const value = if (doc.result) |result| result.declValue(decl) else null;
        if (value) |v| {
            out.writeAll(": ") catch return error.OutOfMemory;
            writePreview(out, v, 0) catch return error.OutOfMemory;
        }
        out.writeAll("\n```") catch return error.OutOfMemory;

        // Doc comments.
        const has_docs = doc.tree.firstDocComment(decl) != null;
        if (doc.tree.firstDocComment(decl)) |first| {
            out.writeAll("\n\n") catch return error.OutOfMemory;
            var t = first;
            while (doc.tree.tokenTag(t) == .doc_comment) : (t += 1) {
                const text = doc.tree.tokenSlice(t)["///".len..];
                out.print("{s}\n", .{std.mem.trim(u8, text, " ")}) catch return error.OutOfMemory;
            }
        }

        // What the schema expects here.
        if (doc.tag(decl) == .field) if (try doc.schemaField(arena, decl)) |f| {
            out.print("\n\nSchema: {s}", .{schema.describe(f.type)}) catch return error.OutOfMemory;
            if (f.type.default) |default| {
                out.writeAll(", default `") catch return error.OutOfMemory;
                writePreview(out, default, 0) catch return error.OutOfMemory;
                out.writeAll("`") catch return error.OutOfMemory;
            }
            // The schema's doc, unless the field documents itself.
            if (!has_docs and f.doc.len != 0) out.print("\n\n{s}", .{f.doc}) catch return error.OutOfMemory;
        };
        return w.written();
    }

    fn describeMember(arena: Allocator, name: []const u8, member: *const Library.Member) Allocator.Error![]const u8 {
        var w: std.Io.Writer.Allocating = .init(arena);
        const out = &w.writer;
        out.print("```sdn\n{s}: ", .{name}) catch return error.OutOfMemory;
        writePreview(out, member.value, 0) catch return error.OutOfMemory;
        out.writeAll("\n```") catch return error.OutOfMemory;
        if (member.doc.len != 0) out.print("\n\n{s}", .{member.doc}) catch return error.OutOfMemory;
        return w.written();
    }

    // -- Definition ---------------------------------------------------------------

    /// Where the name at `offset` is declared, if it is declared in the document.
    pub fn definition(doc: *const Document, offset: usize) ?Loc {
        const token = doc.tokenAt(offset) orelse return null;
        const node = doc.token_nodes[token];
        if (node == 0) return null;
        return switch (doc.tag(node)) {
            .identifier, .field_access, .unit_literal => switch (doc.sema.targets[node]) {
                .field, .use => |decl| doc.tokenLoc(doc.declName(decl)),
                else => null,
            },
            else => null,
        };
    }

    // -- Completion ---------------------------------------------------------------

    /// Completions for the cursor at `offset`. Works on the text before the
    /// cursor, so it also works while the line doesn't parse.
    pub fn completions(doc: *const Document, arena: Allocator, offset: usize) Allocator.Error![]const Completion {
        const end = @min(offset, doc.source.len);
        // The path being typed, e.g. `std.math.po` or `meta.`.
        var start = end;
        while (start > 0 and (std.ascii.isAlphanumeric(doc.source[start - 1]) or doc.source[start - 1] == '_' or doc.source[start - 1] == '.')) start -= 1;
        const path = doc.source[start..end];

        var list: std.ArrayList(Completion) = .empty;

        // The text since the start of the current item: `name: .fa` or `na`.
        var item_start = start;
        while (item_start > 0 and switch (doc.source[item_start - 1]) {
            '\n', '{', ',' => false,
            else => true,
        }) item_start -= 1;
        const item = std.mem.trimStart(u8, doc.source[item_start..end], " \t\r");

        // A field name: offer the schema's missing fields.
        if (isName(item)) {
            if (try doc.fieldCompletions(arena, doc.containerAt(offset), &list)) return list.items;
        }
        // The start of a value: offer what the schema allows.
        if (std.mem.indexOfScalar(u8, item, ':')) |colon| {
            const name = std.mem.trim(u8, item[0..colon], " \t");
            const value = std.mem.trimStart(u8, item[colon + 1 ..], " \t");
            if (isName(name) and (value.len == 0 or (value[0] == '.' and isName(value[1..])) or isName(value))) {
                const has_dot = value.len != 0 and value[0] == '.';
                try doc.valueCompletions(arena, doc.containerAt(offset), name, has_dot, &list);
                if (has_dot) return list.items;
            }
        }

        // Enum literals and numbers (units) have no other completions.
        if (path.len != 0 and (path[0] == '.' or std.ascii.isDigit(path[0]))) return list.items;
        const last_dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse {
            try doc.topLevelCompletions(arena, &list);
            return list.items;
        };

        var segments = std.mem.splitScalar(u8, path[0..last_dot], '.');
        var place = doc.placeOfName(segments.first());
        while (segments.next()) |name| place = doc.memberPlace(place, name, 0);
        try doc.memberCompletions(arena, place, &list);
        return list.items;
    }

    /// Fields of the schema type of `container` that it doesn't have yet.
    /// Returns false if there is no schema for it.
    fn fieldCompletions(doc: *const Document, arena: Allocator, container: Node.Index, list: *std.ArrayList(Completion)) Allocator.Error!bool {
        if (doc.tag(container) != .object and doc.tag(container) != .root) return false;
        const fields = fieldsOf(try doc.expectedType(arena, container) orelse return false) orelse return false;
        const items = if (container == 0) doc.tree.rootItems() else doc.tree.containerItems(container);
        for (fields) |f| {
            const present = for (items) |item| {
                if (doc.tag(item) == .field and std.mem.eql(u8, doc.tree.identifierName(doc.mainToken(item)), f.name)) break true;
            } else false;
            if (present) continue;
            const is_object = unwrapOptional(f.type).kind == .@"struct";
            try list.append(arena, .{
                .label = f.name,
                .kind = .field,
                .detail = schema.describe(f.type),
                .documentation = f.doc,
                .insert_text = try std.fmt.allocPrint(arena, "{s}{s}", .{ f.name, if (is_object) "{" else ": " }),
            });
        }
        return true;
    }

    /// Values allowed for the field `name` in `container`: enum literals,
    /// union fields without payload, bools, null.
    fn valueCompletions(doc: *const Document, arena: Allocator, container: Node.Index, name: []const u8, has_dot: bool, list: *std.ArrayList(Completion)) Allocator.Error!void {
        const fields = fieldsOf(try doc.expectedType(arena, container) orelse return) orelse return;
        const t = for (fields) |f| {
            if (std.mem.eql(u8, f.name, name)) break f.type;
        } else return;
        if (t.kind == .optional and !has_dot) try list.append(arena, .{ .label = "null", .kind = .keyword });
        const prefix = if (has_dot) "" else ".";
        switch (unwrapOptional(t).kind) {
            .@"enum" => |names| for (names) |n| {
                try list.append(arena, .{ .label = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, n }), .kind = .enum_member });
            },
            .@"union" => |union_fields| for (union_fields) |f| {
                if (f.type.kind == .void) try list.append(arena, .{ .label = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, f.name }), .kind = .enum_member, .documentation = f.doc });
            },
            .bool => if (!has_dot) {
                try list.append(arena, .{ .label = "true", .kind = .keyword });
                try list.append(arena, .{ .label = "false", .kind = .keyword });
            },
            else => {},
        }
    }

    fn topLevelCompletions(doc: *const Document, arena: Allocator, list: *std.ArrayList(Completion)) Allocator.Error!void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (doc.tree.rootItems()) |item| {
            if (doc.tag(item) == .use_directive) continue;
            const name = doc.tree.identifierName(doc.declName(item));
            if ((try seen.getOrPut(arena, name)).found_existing) continue;
            try list.append(arena, try doc.declCompletion(arena, item));
        }
        // `use` bindings anywhere in the document.
        for (doc.tree.nodes.items(.tag), 0..) |t, i| {
            if (t != .use) continue;
            const name = doc.tree.identifierName(doc.declName(@intCast(i)));
            if ((try seen.getOrPut(arena, name)).found_existing) continue;
            try list.append(arena, try doc.declCompletion(arena, @intCast(i)));
        }
        for (doc.libraries) |lib| {
            if ((try seen.getOrPut(arena, lib.name)).found_existing) continue;
            try list.append(arena, .{ .label = lib.name, .kind = .module, .detail = "library", .documentation = lib.library.doc });
        }
        for ([_][]const u8{ "use", "if", "else", "switch", "true", "false", "null", "and", "or", "orelse" }) |keyword| {
            try list.append(arena, .{ .label = keyword, .kind = .keyword });
        }
    }

    fn declCompletion(doc: *const Document, arena: Allocator, decl: Node.Index) Allocator.Error!Completion {
        const is_use = doc.tag(decl) == .use;
        var detail: []const u8 = "";
        if (doc.result) |result| if (result.declValue(decl)) |value| {
            var w: std.Io.Writer.Allocating = .init(arena);
            writePreview(&w.writer, value, 0) catch return error.OutOfMemory;
            detail = w.written();
        };
        const name = doc.tree.identifierName(doc.declName(decl));
        var insert: ?[]const u8 = null;
        if (doc.result) |result| if (result.declValue(decl)) |value| {
            if (value.resolved() == .function) insert = try callInsert(arena, name, value.resolved().function);
        };
        return .{
            .label = name,
            .kind = if (is_use) .variable else .field,
            .detail = detail,
            .insert_text = insert,
        };
    }

    /// Something whose members can be listed.
    const Place = union(enum) {
        none,
        /// A `field` or `use` node.
        decl: Node.Index,
        object: Node.Index,
        library: *const Library,
        value: Value,
    };

    fn placeOfName(doc: *const Document, name: []const u8) Place {
        for (doc.tree.rootItems()) |item| {
            if (doc.tag(item) == .field and std.mem.eql(u8, doc.tree.identifierName(doc.mainToken(item)), name)) return .{ .decl = item };
        }
        for (doc.tree.nodes.items(.tag), 0..) |t, i| {
            if (t == .use and std.mem.eql(u8, doc.tree.identifierName(doc.declName(@intCast(i))), name)) return .{ .decl = @intCast(i) };
        }
        if (doc.findLibrary(name)) |lib| return .{ .library = lib };
        return .none;
    }

    /// Follows declarations and paths to an object node, a library or a value.
    fn resolvePlace(doc: *const Document, place: Place, depth: usize) Place {
        if (depth > 32) return .none;
        switch (place) {
            .decl => |decl| {
                const value = doc.data(decl).lhs;
                if (value == 0) return if (doc.findLibrary(doc.tree.identifierName(doc.declName(decl)))) |lib| .{ .library = lib } else .none;
                const from_source = doc.placeOfExpr(value, depth + 1);
                if (from_source != .none) return from_source;
                if (doc.result) |result| if (result.declValue(decl)) |v| return placeOfValue(v);
                return .none;
            },
            else => return place,
        }
    }

    fn placeOfExpr(doc: *const Document, expr: Node.Index, depth: usize) Place {
        return switch (doc.tag(expr)) {
            .object => .{ .object = expr },
            .use_expr, .grouped_expression => doc.placeOfExpr(doc.data(expr).lhs, depth + 1),
            .identifier, .field_access => switch (doc.sema.targets[expr]) {
                .field, .use => |decl| doc.resolvePlace(.{ .decl = decl }, depth + 1),
                .member => |m| placeOfValue(m.value),
                .library => |lib| .{ .library = lib },
                .none => .none,
            },
            else => .none,
        };
    }

    fn placeOfValue(value: Value) Place {
        return switch (value) {
            .library => |lib| .{ .library = lib },
            .object => .{ .value = value },
            else => .none,
        };
    }

    fn memberPlace(doc: *const Document, place: Place, name: []const u8, depth: usize) Place {
        if (depth > 32) return .none;
        switch (doc.resolvePlace(place, 0)) {
            .object => |object| for (doc.tree.containerItems(object)) |item| {
                if (doc.tag(item) == .field and std.mem.eql(u8, doc.tree.identifierName(doc.mainToken(item)), name)) return .{ .decl = item };
            },
            .library => |lib| {
                if (lib.get(name)) |m| return placeOfValue(m.value);
                if (lib.value) |own| return doc.memberPlace(placeOfValue(own), name, depth + 1);
            },
            .value => |value| if (value == .object) for (value.object) |f| {
                if (std.mem.eql(u8, f.name, name)) return placeOfValue(f.value);
            },
            .decl, .none => {},
        }
        return .none;
    }

    fn memberCompletions(doc: *const Document, arena: Allocator, place: Place, list: *std.ArrayList(Completion)) Allocator.Error!void {
        switch (doc.resolvePlace(place, 0)) {
            .object => |object| for (doc.tree.containerItems(object)) |item| {
                // `use` bindings are private.
                if (doc.tag(item) == .field) try list.append(arena, try doc.declCompletion(arena, item));
            },
            .library => |lib| {
                for (lib.members.keys(), lib.members.values()) |name, member| {
                    try list.append(arena, .{
                        .label = name,
                        .kind = switch (member.value) {
                            .function => .function,
                            .library => .module,
                            .unit => .unit,
                            else => .constant,
                        },
                        .detail = member.value.kindName(),
                        .documentation = member.doc,
                        .insert_text = if (member.value == .function) try callInsert(arena, name, member.value.function) else null,
                    });
                }
                if (lib.value) |own| try doc.memberCompletions(arena, placeOfValue(own), list);
            },
            .value => |value| if (value == .object) for (value.object) |f| {
                try list.append(arena, .{ .label = f.name, .kind = .field, .detail = f.value.kindName() });
            },
            .decl, .none => {},
        }
    }
};

/// How a function is called: `name{` if it takes a single object, else `name(`.
fn callInsert(arena: Allocator, name: []const u8, function: *const @import("Value.zig").Function) Allocator.Error![]const u8 {
    const takes_object = if (function.params) |params| params.len == 1 and unwrapType(params[0]).kind == .@"struct" else false;
    return std.fmt.allocPrint(arena, "{s}{s}", .{ name, if (takes_object) "{" else "(" });
}

fn unwrapType(t: *const Type) *const Type {
    return switch (t.kind) {
        .optional => |inner| inner,
        else => t,
    };
}

/// Whether `text` is empty or a plain name (letters, digits, `_`).
fn isName(text: []const u8) bool {
    for (text, 0..) |c, i| {
        if (!(std.ascii.isAlphabetic(c) or c == '_' or (i != 0 and std.ascii.isDigit(c)))) return false;
    }
    return true;
}

/// A short SDN-like preview of a value, cut off when it gets long.
pub fn writePreview(w: *std.Io.Writer, value: Value, depth: usize) std.Io.Writer.Error!void {
    if (depth > 3) return w.writeAll("…");
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .int, .float, .quantity => try w.print("{f}", .{Eval.fmtScalar(value)}),
        .string => |s| {
            const shown = s[0..@min(s.len, 80)];
            try w.print("\"{f}{s}\"", .{ std.zig.fmtString(shown), if (s.len > shown.len) "…" else "" });
        },
        .enum_literal => |name| try w.print(".{s}", .{name}),
        .list => |items| {
            try w.writeAll("[ ");
            for (items[0..@min(items.len, 5)], 0..) |item, i| {
                if (i != 0) try w.writeAll(", ");
                try writePreview(w, item, depth + 1);
            }
            if (items.len > 5) try w.writeAll(", …");
            try w.writeAll(" ]");
        },
        .object => |fields| {
            if (fields.len == 0) return w.writeAll("{}");
            try w.writeAll("{ ");
            for (fields[0..@min(fields.len, 5)], 0..) |f, i| {
                if (i != 0) try w.writeAll(", ");
                try w.print("{s}: ", .{f.name});
                try writePreview(w, f.value, depth + 1);
            }
            if (fields.len > 5) try w.writeAll(", …");
            try w.writeAll(" }");
        },
        .function => |f| {
            // Declared functions show their signature.
            try w.writeAll("fn(");
            if (f.params) |params| for (params, 0..) |p, i| {
                if (i != 0) try w.writeAll(", ");
                try w.writeAll(schema.describe(p));
            } else try w.writeAll("…");
            try w.writeAll(")");
            if (f.returns) |r| try w.print(" -> {s}", .{schema.describe(r)});
        },
        .library => |lib| if (lib.value) |own| try writePreview(w, own, depth) else try w.writeAll("library"),
        .unit => |u| try w.print("unit {s} ({s})", .{ u.name, u.dimension }),
        .decl_call => |call| try w.print(".{s}(…)", .{call.name}),
        .type => |t| try w.print("type: {s}", .{schema.describe(t)}),
        .unknown => |t| try w.print("{s} (known when the program runs)", .{schema.describe(t)}),
    }
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const stdlib = @import("stdlib.zig");

const TestDoc = struct {
    lib: Library,
    doc: *Document,
    arena: std.heap.ArenaAllocator,

    fn init(t: *TestDoc, source: []const u8) !void {
        t.lib = try stdlib.createStdLibrary(testing.allocator, .{});
        t.arena = .init(testing.allocator);
        const libs = try t.arena.allocator().dupe(Library.Named, &.{.{ .name = "std", .library = &t.lib }});
        t.doc = try Document.init(testing.allocator, source, .{ .libraries = libs });
    }

    fn deinit(t: *TestDoc) void {
        t.doc.deinit();
        t.arena.deinit();
        t.lib.deinit(testing.allocator);
    }

    fn offsetOf(t: *TestDoc, needle: []const u8) usize {
        return std.mem.indexOf(u8, t.doc.source, needle).?;
    }
};

test "diagnostics" {
    var t: TestDoc = undefined;
    try t.init("a: \"$b#\"\nb: 1\nc: \"$b##x\"\nd: \"$b#.x\"");
    defer t.deinit();
    const diags = try t.doc.diagnostics(t.arena.allocator());
    try testing.expectEqual(@as(usize, 1), diags.len);
    try testing.expect(diags[0].severity == .warning);
    try testing.expectEqual(@as(usize, 6), diags[0].loc.start);

    var t2: TestDoc = undefined;
    try t2.init("a: b\nc: 1 +");
    defer t2.deinit();
    const diags2 = try t2.doc.diagnostics(t2.arena.allocator());
    try testing.expectEqual(@as(usize, 2), diags2.len);
}

test "semantic tokens" {
    var t: TestDoc = undefined;
    try t.init(
        \\use std
        \\use pt: std.units.pt
        \\// comment
        \\/// doc
        \\a{ b: 12pt, c: std.math.pow(2, 3) }
        \\d: "$a.b#x"
        \\e: .linux
    );
    defer t.deinit();
    const tokens = try t.doc.semanticTokens(t.arena.allocator());
    const Expect = struct { []const u8, TokenType };
    const expected = [_]Expect{
        .{ "use", .keyword },     .{ "std", .namespace },    .{ "use", .keyword },   .{ "pt", .type },
        .{ "std", .namespace },   .{ "units", .namespace },  .{ "pt", .type },       .{ "// comment", .comment },
        .{ "/// doc", .comment }, .{ "a", .property },       .{ "b", .property },    .{ "12", .number },
        .{ "pt", .type },         .{ "c", .property },       .{ "std", .namespace }, .{ "math", .namespace },
        .{ "pow", .function },    .{ "2", .number },         .{ "3", .number },      .{ "d", .property },
        .{ "\"", .string },       .{ "$", .operator },       .{ "a", .property },    .{ "b", .property },
        .{ "#", .operator },      .{ "x", .string },         .{ "\"", .string },     .{ "e", .property },
        .{ ".", .enumMember },    .{ "linux", .enumMember },
    };
    for (expected, 0..) |e, i| {
        const token = tokens[i];
        testing.expectEqualStrings(e[0], t.doc.source[token.loc.start..token.loc.end]) catch |err| {
            std.debug.print("token {d}\n", .{i});
            return err;
        };
        try testing.expectEqual(e[1], token.type);
    }
    try testing.expectEqual(expected.len, tokens.len);
}

test "hover and definition" {
    var t: TestDoc = undefined;
    try t.init(
        \\/// The name.
        \\name: "sdn"
        \\use std
        \\x: name
        \\y: std.math.pi
    );
    defer t.deinit();
    const a = t.arena.allocator();
    const ref = t.offsetOf("x: name") + 3;
    try testing.expectEqualStrings("```sdn\nname: \"sdn\"\n```\n\nThe name.\n", (try t.doc.hover(a, ref)).?);
    const def = t.doc.definition(ref).?;
    try testing.expectEqualStrings("name", t.doc.source[def.start..def.end]);
    const pi = (try t.doc.hover(a, t.offsetOf("pi"))).?;
    try testing.expect(std.mem.startsWith(u8, pi, "```sdn\npi: 3.14159"));
    try testing.expect(t.doc.definition(t.offsetOf("pi")) == null);
}

test "completion" {
    var t: TestDoc = undefined;
    try t.init(
        \\use std
        \\meta{ name: "x", version: 3, use hidden: 1 }
        \\alias: meta
        \\a: meta.
        \\b: alias.
        \\c: std.math.
        \\d: "$meta."
    );
    defer t.deinit();
    const a = t.arena.allocator();
    const labels = struct {
        fn labels(arena: Allocator, items: []const Completion) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (items) |item| {
                try out.appendSlice(arena, item.label);
                try out.append(arena, ' ');
            }
            return out.items;
        }
    }.labels;
    // The document has a syntax error at `meta.`, but completion still works.
    try testing.expectEqualStrings("name version ", try labels(a, try t.doc.completions(a, t.offsetOf("meta.\n") + 5)));
    try testing.expectEqualStrings("name version ", try labels(a, try t.doc.completions(a, t.offsetOf("alias.\n") + 6)));
    try testing.expectEqualStrings("pi e pow sqrt abs min max ", try labels(a, try t.doc.completions(a, t.offsetOf("math.\n") + 5)));
    try testing.expectEqualStrings("name version ", try labels(a, try t.doc.completions(a, t.offsetOf("meta.\"") + 5)));
    const top = try labels(a, try t.doc.completions(a, t.offsetOf("alias")));
    for ([_][]const u8{ "meta ", "alias ", "std ", "hidden ", "switch " }) |name| {
        try testing.expect(std.mem.indexOf(u8, top, name) != null);
    }
}

test "schema problems are diagnostics" {
    var t: TestDoc = undefined;
    t.lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer t.lib.deinit(testing.allocator);
    var types_lib = try schema.createTypesLibrary(testing.allocator);
    defer types_lib.deinit(testing.allocator);
    t.arena = .init(testing.allocator);
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const libs: []const Library.Named = &.{ .{ .name = "std", .library = &t.lib }, .{ .name = "types", .library = &types_lib } };
    var message: []const u8 = "";
    const s = try schema.load(a, "use types\nport: types.int{ max: 9 }\nname: types.string", "s.sdn", libs, &message);

    const doc = try Document.init(testing.allocator, "port: 10", .{ .libraries = libs, .schema = s });
    defer doc.deinit();
    const diags = try doc.diagnostics(a);
    try testing.expectEqual(@as(usize, 2), diags.len);
    try testing.expectEqualStrings("port: 10 is more than the maximum 9", diags[0].message);
    try testing.expectEqualStrings("port", doc.source[diags[0].loc.start..diags[0].loc.end]);
    try testing.expectEqualStrings("missing field 'name'", diags[1].message);
}

test "schema completion and hover" {
    var t: TestDoc = undefined;
    t.lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer t.lib.deinit(testing.allocator);
    var types_lib = try schema.createTypesLibrary(testing.allocator);
    defer types_lib.deinit(testing.allocator);
    t.arena = .init(testing.allocator);
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const libs: []const Library.Named = &.{ .{ .name = "std", .library = &t.lib }, .{ .name = "types", .library = &types_lib } };
    var message: []const u8 = "";
    const s = try schema.load(a,
        \\use types
        \\/// The display name.
        \\name: types.string
        \\port: types.int{ default: 80 }
        \\mode: types.enum(.fast, .safe)
        \\debug: types.bool
        \\owner: types.optional(types.string)
        \\window: types.struct{ width: types.int, height: types.int }
        \\backend: types.union{ none: types.void, file: types.string }
    , "s.sdn", libs, &message);

    const source =
        \\name: "x"
        \\window{ width: 1, }
        \\mode: .
        \\debug: 
        \\backend: 
        \\
    ;
    const doc = try Document.init(testing.allocator, source, .{ .libraries = libs, .schema = s });
    defer doc.deinit();
    const labels = struct {
        fn labels(arena: Allocator, items: []const Completion) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (items) |item| {
                try out.appendSlice(arena, item.label);
                try out.append(arena, ' ');
            }
            return out.items;
        }
    }.labels;
    const at = struct {
        fn at(text: []const u8, needle: []const u8) usize {
            return std.mem.indexOf(u8, text, needle).? + needle.len;
        }
    }.at;

    // Field names the schema still expects, at the root and in `window`.
    const root_fields = try doc.completions(a, source.len);
    try testing.expectEqualStrings("port debug owner backend ", try labels(a, root_fields));
    try testing.expectEqualStrings("port: ", root_fields[0].insert_text.?);
    try testing.expectEqualStrings("height ", try labels(a, try doc.completions(a, at(source, "width: 1, "))));
    // Values.
    try testing.expectEqualStrings("fast safe ", try labels(a, try doc.completions(a, at(source, "mode: ."))));
    try testing.expect(std.mem.startsWith(u8, try labels(a, try doc.completions(a, at(source, "debug: "))), "true false "));
    try testing.expect(std.mem.startsWith(u8, try labels(a, try doc.completions(a, at(source, "backend: "))), ".none "));

    // Hover shows the schema's type and doc.
    const hover_text = (try doc.hover(a, 1)).?;
    try testing.expect(std.mem.indexOf(u8, hover_text, "Schema: a string") != null);
    try testing.expect(std.mem.indexOf(u8, hover_text, "The display name.") != null);
}

test "fields of builtin functions" {
    var std_lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer std_lib.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{ .libraries = &.{.{ .name = "std", .library = &std_lib }}, .builtins_by_use = true };
    const labels = struct {
        fn labels(alloc: Allocator, items: []const Completion) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (items) |item| {
                try out.appendSlice(alloc, item.insert_text orelse item.label);
                try out.append(alloc, ' ');
            }
            return out.items;
        }
    }.labels;

    // A library file: the fields of `lib.function{ ... }`.
    const source = "use lib\nuse types\nf: lib.function{ returns: types.int, }\n";
    const doc = try Document.init(testing.allocator, source, options);
    defer doc.deinit();
    const inside = std.mem.indexOf(u8, source, "int, ").? + "int, ".len;
    try testing.expectEqualStrings("params:  doc:  run:  ", try labels(a, try doc.completions(a, inside)));
    // Hover shows the option's doc.
    const hover_text = (try doc.hover(a, std.mem.indexOf(u8, source, "returns").?)).?;
    try testing.expect(std.mem.indexOf(u8, hover_text, "The result type.") != null);
    // Functions taking one object complete with `{`, others with `(`.
    const members = try labels(a, try doc.completions(a, std.mem.indexOf(u8, source, "lib.").? + 4));
    try testing.expectEqualStrings("function{ unit{ namespace{ ", members);

    // A document: the fields of `std.config{ ... }`.
    const config_source = "use std.config{  }\n";
    const config_doc = try Document.init(testing.allocator, config_source, options);
    defer config_doc.deinit();
    try testing.expectEqualStrings("schema:  libraries:  ", try labels(a, try config_doc.completions(a, "use std.config{ ".len)));
    try testing.expect(std.mem.indexOf(u8, try labels(a, try config_doc.completions(a, "use std.".len)), "config{ ") != null);

    const math_source = "use std\nx: std.math.\n";
    const math_doc = try Document.init(testing.allocator, math_source, options);
    defer math_doc.deinit();
    try testing.expect(std.mem.indexOf(u8, try labels(a, try math_doc.completions(a, math_source.len - 1)), "pow( ") != null);
}

test "documents being typed" {
    // Every prefix of the showcase is a document someone could be typing.
    const source = @embedFile("test.sdn");
    var lib = try stdlib.createStdLibrary(testing.allocator, .{});
    defer lib.deinit(testing.allocator);
    const libs: []const Library.Named = &.{.{ .name = "std", .library = &lib }};
    var len: usize = 0;
    while (len <= source.len) : (len += 7) {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const doc = try Document.init(testing.allocator, source[0..len], .{ .libraries = libs });
        defer doc.deinit();
        _ = try doc.diagnostics(arena.allocator());
        _ = try doc.semanticTokens(arena.allocator());
        _ = try doc.hover(arena.allocator(), len);
        _ = try doc.completions(arena.allocator(), len);
    }
}

test "showcase file analyzes" {
    var t: TestDoc = undefined;
    try t.init(@embedFile("test.sdn"));
    defer t.deinit();
    const a = t.arena.allocator();
    _ = try t.doc.diagnostics(a);
    _ = try t.doc.semanticTokens(a);
    // Hover over every byte must not crash.
    for (0..t.doc.source.len) |i| {
        _ = try t.doc.hover(a, i);
        _ = t.doc.definition(i);
        _ = try t.doc.completions(a, i);
    }
}
