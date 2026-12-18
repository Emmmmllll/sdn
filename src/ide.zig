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
const Module = @import("Module.zig");
const Value = @import("Value.zig").Value;
const Type = @import("Value.zig").Type;
const schema = @import("schema.zig");
const analysis = @import("analysis.zig");
const methods_mod = @import("methods.zig");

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
pub const TokenType = enum { namespace, type, enumMember, property, variable, function, keyword, string, number, operator, comment, parameter };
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
    /// `insert_text` is a snippet: `$0` marks where the cursor goes.
    snippet: bool = false,
    /// What the editor matches the typed text against, if not the label.
    filter_text: ?[]const u8 = null,
    /// The typed text this completion replaces.
    replace: ?Loc = null,
    /// Text inserted elsewhere, e.g. `use std` for `std.math.max`.
    import: ?struct { offset: usize, text: []const u8 } = null,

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
    libraries: []const Module.Named,
    /// The schema the document is checked against, if any.
    schema: ?*const Type = null,
    /// Problems with what `std.schema` and `std.library` name.
    config_errors: []const analysis.Message = &.{},
    /// The schema and library files the document's configuration names.
    dependencies: []const []const u8 = &.{},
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
        doc.dependencies = result.dependencies;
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
                .field, .identifier, .lambda_param => doc.token_nodes[main] = node,
                .use, .unit_literal, .enum_literal => doc.token_nodes[main + 1] = node,
                .field_access => doc.token_nodes[d.rhs] = node,
                // The `=>` of a lambda: hover shows its signature.
                .lambda, .lambda_variadic => doc.token_nodes[main] = node,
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

    fn findLibrary(doc: *const Document, name: []const u8) ?*const Module {
        for (doc.libraries) |lib| if (std.mem.eql(u8, lib.name, name)) return lib.module;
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
                        break try doc.paramType(arena, doc.data(parent).lhs, 0) orelse return null;
                    },
                    .call => {
                        const call = doc.tree.extraData(doc.data(parent).rhs, Node.Call);
                        const args = doc.tree.extraRange(call.args_start, call.args_end);
                        const index = std.mem.indexOfScalar(Node.Index, args, n) orelse return null;
                        const callee = doc.data(parent).lhs;
                        // An argument of an init call like `.file(...)`:
                        // the parameter of that form of the expected type.
                        if (doc.tag(callee) == .enum_literal) {
                            break try doc.declParamType(arena, parent, index) orelse return null;
                        }
                        break try doc.paramType(arena, callee, index) orelse return null;
                    },
                    else => return null,
                },
            }
            n = parent;
        };
        std.mem.reverse(Ast.PathSegment, reversed.items);
        return typeAt(base, reversed.items);
    }

    /// The type of argument `index` of an init call (`.file("x")`): the
    /// parameter of that init of the expected type.
    fn declParamType(doc: *const Document, arena: Allocator, call: Node.Index, index: usize) Allocator.Error!?*const Type {
        const expected = try doc.expectedType(arena, call) orelse return null;
        const name = doc.tree.identifierName(doc.mainToken(doc.data(call).lhs) + 1);
        const init_member = unwrapOptional(expected).findInitDecl(name) orelse return null;
        if (init_member.value != .function) return null;
        return argType(init_member.value.function, index);
    }

    /// The type of parameter `index` of what `callee` names: a function's
    /// parameter, or the options when refining a type (`types.int{ ... }`).
    fn paramType(doc: *const Document, arena: Allocator, callee: Node.Index, index: usize) Allocator.Error!?*const Type {
        const value = doc.calleeValue(callee) orelse return null;
        switch (value) {
            .function => |function| return argType(function, index),
            .type => |t| return if (index == 0) try schema.refineOptions(arena, t) else null,
            else => return null,
        }
    }

    fn calleeFunction(doc: *const Document, callee: Node.Index) ?*const @import("Value.zig").Function {
        const value = doc.calleeValue(callee) orelse return null;
        return if (value == .function) value.function else null;
    }

    /// The value a callee names, as far as it is known without running.
    fn calleeValue(doc: *const Document, callee: Node.Index) ?Value {
        const value: Value = switch (doc.sema.targets[callee]) {
            .member => |m| m.value,
            .module => |lib| .{ .module = lib },
            .param => return null,
            .field, .use => |decl| blk: {
                const result = doc.result orelse return null;
                break :blk result.declValue(decl) orelse return null;
            },
            // `host.Path.file`: an init of a type.
            .none => blk: {
                if (doc.tag(callee) != .field_access) return null;
                const base = doc.calleeValue(doc.data(callee).lhs) orelse return null;
                if (base != .type) return null;
                const name = doc.tree.identifierName(doc.data(callee).rhs);
                break :blk (base.type.findInitDecl(name) orelse return null).value;
            },
        };
        return value.resolved();
    }

    /// The type at `path` below `base`.
    fn typeAt(base: *const Type, path: []const Ast.PathSegment) ?*const Type {
        var t = base;
        for (path) |segment| {
            t = unwrapOptional(t);
            t = switch (segment) {
                .field => |name| fieldType(t, name) orelse return null,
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

    /// The type of field `name` in an object of type `t`.
    fn fieldType(t: *const Type, name: []const u8) ?*const Type {
        return switch (unwrapOptional(t).kind) {
            .@"struct", .@"union" => |fields| for (fields) |f| {
                if (std.mem.eql(u8, f.name, name)) break f.type;
            } else null,
            .map => |element| element,
            else => null,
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
            const loc: Loc = if (Value.SourceToken.in(issue.at, doc.tree) orelse doc.tree.locatePath(issue.path)) |token| doc.tokenLoc(token) else .{ .start = 0, .end = 0 };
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
            .lambda_param => .{ .type = .parameter, .modifiers = decl_bit },
            .identifier, .field_access => switch (doc.sema.targets[node]) {
                .field => .{ .type = .property },
                .use => |use| .{ .type = doc.useType(use) },
                .member => |m| .{ .type = valueType(m.value) },
                .module => .{ .type = .namespace },
                .param => .{ .type = .parameter },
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
            .module => .namespace,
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
                .module => |lib| try std.fmt.allocPrint(arena, "library\n\n{s}", .{lib.doc}),
                .param => |param| try doc.describeParam(arena, param),
                // `p.dir`, `p.join`, `T.file`: parts of types.
                .none => if (doc.tag(node) == .field_access) try doc.describeTypePart(arena, node) else null,
            },
            .lambda_param => try doc.describeParam(arena, node),
            .lambda, .lambda_variadic => try doc.describeLambda(arena, node),
            .enum_literal => try doc.describeEnumLiteral(arena, node),
            else => null,
        };
    }

    /// `(parameter) x: an integer`, with the type from the lambda's first call.
    fn describeParam(doc: *const Document, arena: Allocator, param: Node.Index) Allocator.Error![]const u8 {
        const name = doc.tree.tokenSlice(doc.mainToken(param));
        const value = doc.paramValue(param) orelse return std.fmt.allocPrint(arena, "```sdn\n(parameter) {s}\n```", .{name});
        return std.fmt.allocPrint(arena, "```sdn\n(parameter) {s}: {s}\n```", .{ name, try describeValue(arena, value) });
    }

    /// `[x, y] => ...` with what its parameters hold and what it gives.
    fn describeLambda(doc: *const Document, arena: Allocator, lambda: Node.Index) Allocator.Error!?[]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        const info = doc.tree.extraData(doc.data(lambda).lhs, Node.Lambda);
        const params = doc.tree.extraRange(info.params_start, info.params_end);
        const call = if (doc.result) |result| result.lambda_calls[lambda] else Eval.LambdaCall{};
        w.writeAll("```sdn\n") catch return error.OutOfMemory;
        if (doc.tag(lambda) == .lambda_variadic) {
            w.print("{s} => ...", .{doc.tree.tokenSlice(doc.mainToken(params[0]))}) catch return error.OutOfMemory;
        } else {
            w.writeAll("[") catch return error.OutOfMemory;
            for (params, 0..) |param, i| w.print("{s}{s}", .{ if (i == 0) "" else ", ", doc.tree.tokenSlice(doc.mainToken(param)) }) catch return error.OutOfMemory;
            w.writeAll("] => ...") catch return error.OutOfMemory;
        }
        w.writeAll("\n```") catch return error.OutOfMemory;
        if (call.args) |args| {
            w.writeAll("\n") catch return error.OutOfMemory;
            for (params, 0..) |param, i| {
                const v = if (doc.tag(lambda) == .lambda_variadic) args[0] else args[i];
                w.print("\n- `{s}`: {s}", .{ doc.tree.tokenSlice(doc.mainToken(param)), try describeValue(arena, v) }) catch return error.OutOfMemory;
            }
            if (call.result) |result| w.print("\n- gives {s}", .{try describeValue(arena, result)}) catch return error.OutOfMemory;
        } else {
            w.writeAll("\n\nNot called, so the parameter types are unknown.") catch return error.OutOfMemory;
        }
        return out.written();
    }

    /// What a lambda parameter held in the lambda's first call.
    fn paramValue(doc: *const Document, param: Node.Index) ?Value {
        const result = doc.result orelse return null;
        const lambda = doc.parents[param];
        if (lambda == no_parent or lambda >= result.lambda_calls.len) return null;
        const args = result.lambda_calls[lambda].args orelse return null;
        return if (doc.tag(lambda) == .lambda_variadic) args[0] else args[doc.data(param).rhs];
    }

    /// An enum literal or init (`.safe`, `.file(...)`)
    /// described by the type expected where it stands.
    fn describeEnumLiteral(doc: *const Document, arena: Allocator, node: Node.Index) Allocator.Error!?[]const u8 {
        const name = doc.tree.identifierName(doc.mainToken(node) + 1);
        // For `.file(...)`, the expected type is that of the whole call.
        const parent = doc.parents[node];
        const value = if (parent != no_parent and (doc.tag(parent) == .call or doc.tag(parent) == .call_object) and doc.data(parent).lhs == node) parent else node;
        const expected = try doc.expectedType(arena, value) orelse return null;
        const t = unwrapOptional(expected);

        var w: std.Io.Writer.Allocating = .init(arena);
        const out = &w.writer;
        // An init of the expected type: `.file(...)`, `.default`.
        if (t.findInitDecl(name)) |init_member| {
            out.print("```sdn\n.{s}", .{name}) catch return error.OutOfMemory;
            if (init_member.value == .function) {
                out.writeAll("(") catch return error.OutOfMemory;
                writeParams(arena, out, init_member.value.function, false) catch return error.OutOfMemory;
                out.writeAll(")") catch return error.OutOfMemory;
            }
            if (init_member.value == .function) if (init_member.value.function.returns) |r| {
                out.print(" -> {s}", .{schema.describe(r)}) catch return error.OutOfMemory;
            };
            out.writeAll("\n```") catch return error.OutOfMemory;
            if (init_member.doc.len != 0) out.print("\n\n{s}", .{init_member.doc}) catch return error.OutOfMemory;
            // Where it comes from: `pckr.Source`, also for a union's field type.
            const owner = t.initOwner(name) orelse t;
            if (try doc.findType(arena, owner)) |found| {
                out.print("\n\nAn init of `{s}.{s}`", .{ found.top, found.path }) catch return error.OutOfMemory;
            } else {
                out.print("\n\nAn init of {s}", .{schema.describe(owner)}) catch return error.OutOfMemory;
            }
            if (owner != t) out.print(" (one of {s})", .{try schema.describeAlloc(arena, t)}) catch return error.OutOfMemory;
            out.writeAll(".") catch return error.OutOfMemory;
            return w.written();
        }
        switch (t.kind) {
            .@"enum" => |names| {
                out.print("```sdn\n.{s}\n```\n\nOne of", .{name}) catch return error.OutOfMemory;
                for (names, 0..) |n, i| out.print("{s} `.{s}`", .{ if (i == 0) "" else ",", n }) catch return error.OutOfMemory;
                if (t.doc.len != 0) out.print("\n\n{s}", .{t.doc}) catch return error.OutOfMemory;
            },
            .@"union" => |fields| {
                const field = for (fields) |f| {
                    if (std.mem.eql(u8, f.name, name)) break f;
                } else return null;
                out.print("```sdn\n.{s}\n```", .{name}) catch return error.OutOfMemory;
                if (field.doc.len != 0) out.print("\n\n{s}", .{field.doc}) catch return error.OutOfMemory;
            },
            else => return null,
        }
        return w.written();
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
            if (f.default) |default| {
                out.writeAll(", default `") catch return error.OutOfMemory;
                writePreview(out, default.*, 0) catch return error.OutOfMemory;
                out.writeAll("`") catch return error.OutOfMemory;
            }
            // The schema's doc, unless the field documents itself.
            if (!has_docs and f.doc.len != 0) out.print("\n\n{s}", .{f.doc}) catch return error.OutOfMemory;
        };
        return w.written();
    }

    fn describeMember(arena: Allocator, name: []const u8, member: *const Module.Member) Allocator.Error![]const u8 {
        var w: std.Io.Writer.Allocating = .init(arena);
        const out = &w.writer;
        out.print("```sdn\n{s}: ", .{name}) catch return error.OutOfMemory;
        writePreview(out, member.value, 0) catch return error.OutOfMemory;
        out.writeAll("\n```") catch return error.OutOfMemory;
        if (member.doc.len != 0) out.print("\n\n{s}", .{member.doc}) catch return error.OutOfMemory;
        return w.written();
    }

    // -- Definition ---------------------------------------------------------------

    pub const Definition = union(enum) {
        /// In this document.
        local: Loc,
        /// In a library file.
        file: struct { path: []const u8, location: ?Module.Location },
        /// In a library without a file; `libgen` can write it. `library` is
        /// the top-level library's name, `member` the dotted path inside it
        /// ("" for the library itself).
        generated: struct { library: []const u8, member: []const u8 },
    };

    /// Where the name at `offset` is declared.
    pub fn definition(doc: *const Document, arena: Allocator, offset: usize) Allocator.Error!?Definition {
        const token = doc.tokenAt(offset) orelse return null;
        const node = doc.token_nodes[token];
        if (node == 0) return null;
        return switch (doc.tag(node)) {
            // `use name` imports a library: its name leads to the library.
            .use => if (doc.data(node).lhs == 0) doc.libraryDefinition(arena, doc.findLibraryNamed(doc.tree.identifierName(token)) orelse return null) else null,
            .identifier, .field_access, .unit_literal => switch (doc.sema.targets[node]) {
                .field => |decl| .{ .local = doc.tokenLoc(doc.declName(decl)) },
                .use => |decl| if (doc.data(decl).lhs == 0 and doc.tag(node) == .identifier)
                    // `std` in `std.math`: the library itself.
                    doc.libraryDefinition(arena, doc.findLibraryNamed(doc.tree.identifierName(doc.declName(decl))) orelse return null)
                else
                    .{ .local = doc.tokenLoc(doc.declName(decl)) },
                .member => |m| doc.memberDefinition(arena, m),
                .module => |lib| doc.libraryDefinition(arena, lib),
                .param => |param| .{ .local = doc.tokenLoc(doc.mainToken(param)) },
                // `p.name`, `p.join`, `T.file`: members of types.
                .none => if (doc.tag(node) == .field_access) try doc.typeMemberDefinition(arena, node) else null,
            },
            // `.file(...)`: the init of the expected type.
            .enum_literal => try doc.initDefinition(arena, node),
            // A field the schema declares.
            .field => blk: {
                const f = try doc.schemaField(arena, node) orelse break :blk null;
                break :blk sourceDefinition(f.source orelse break :blk null);
            },
            else => null,
        };
    }

    fn sourceDefinition(source: *const Type.Source) Definition {
        return .{ .file = .{ .path = source.path, .location = .{ .line = source.line, .column = source.column, .end_column = source.end_column } } };
    }

    /// An init, method or value field of `t`: where it is declared, or its
    /// place in the generated library that has the type.
    fn typePartDefinition(doc: *const Document, arena: Allocator, t: *const Type, group: []const u8, name: []const u8, source: ?*const Type.Source) Allocator.Error!?Definition {
        if (source) |s| return sourceDefinition(s);
        const found = try doc.findType(arena, t) orelse return null;
        return .{ .generated = .{ .library = found.top, .member = try std.fmt.allocPrint(arena, "{s}.{s}.{s}", .{ found.path, group, name }) } };
    }

    /// The library and path where the type `t` is a member.
    fn findType(doc: *const Document, arena: Allocator, t: *const Type) Allocator.Error!?struct { top: []const u8, path: []const u8 } {
        const Search = struct {
            fn searchType(a: Allocator, lib: *const Module, target: *const Type, path: *std.ArrayList([]const u8), depth: usize) Allocator.Error!bool {
                if (depth > 16) return false;
                for (lib.members.keys(), lib.members.values()) |name, m| {
                    try path.append(a, name);
                    switch (m.value) {
                        .type => |found| if (found == target) return true,
                        .module => |nested| if (try searchType(a, nested, target, path, depth + 1)) return true,
                        else => {},
                    }
                    _ = path.pop();
                }
                return false;
            }
        };
        var path: std.ArrayList([]const u8) = .empty;
        for (doc.libraries) |top| {
            if (try Search.searchType(arena, top.module, t, &path, 0)) return .{ .top = top.name, .path = try std.mem.join(arena, ".", path.items) };
        }
        return null;
    }

    /// `.file` in `.file(...)`: the init of the type expected there.
    fn initDefinition(doc: *const Document, arena: Allocator, node: Node.Index) Allocator.Error!?Definition {
        const name = doc.tree.identifierName(doc.mainToken(node) + 1);
        const parent = doc.parents[node];
        const value = if (parent != no_parent and (doc.tag(parent) == .call or doc.tag(parent) == .call_object) and doc.data(parent).lhs == node) parent else node;
        const t = unwrapOptional(try doc.expectedType(arena, value) orelse return null);
        const init_member = t.findInitDecl(name) orelse return null;
        return doc.typePartDefinition(arena, t.initOwner(name) orelse t, "decls", name, init_member.source);
    }

    /// What `x.name` names when `x` is a type (`T.file`, an init), an opaque
    /// value (a method, or a field of its value view) or a struct only
    /// known at run time.
    const TypePart = struct {
        type: *const Type,
        part: union(enum) { init: *const Type.Member, method: *const Type.Member, value_field: *const Type.Field, field: *const Type.Field },
        name: []const u8,
    };

    fn typePartAt(doc: *const Document, node: Node.Index) ?TypePart {
        const base = doc.data(node).lhs;
        const name = doc.tree.identifierName(doc.data(node).rhs);
        if (doc.calleeValue(base)) |v| if (v == .type) {
            return .{ .type = v.type, .part = .{ .init = v.type.findInitDecl(name) orelse return null }, .name = name };
        };
        const t = switch (doc.resolvePlace(doc.placeOfExpr(base, 0), 0)) {
            .type => |t| t,
            else => return null,
        };
        switch (t.kind) {
            .@"opaque" => |*info| {
                if (info.findMethod(name)) |m| return .{ .type = t, .part = .{ .method = m }, .name = name };
                const vt = info.value_type orelse return null;
                if (vt.kind != .@"struct") return null;
                for (vt.kind.@"struct") |*f| if (std.mem.eql(u8, f.name, name)) return .{ .type = t, .part = .{ .value_field = f }, .name = name };
            },
            .@"struct" => |fields| for (fields) |*f| if (std.mem.eql(u8, f.name, name)) {
                return .{ .type = t, .part = .{ .field = f }, .name = name };
            },
            else => {},
        }
        return null;
    }

    fn typeMemberDefinition(doc: *const Document, arena: Allocator, node: Node.Index) Allocator.Error!?Definition {
        const found = doc.typePartAt(node) orelse return null;
        return switch (found.part) {
            .init => |m| doc.typePartDefinition(arena, found.type.initOwner(found.name) orelse found.type, "decls", found.name, m.source),
            .method => |m| doc.typePartDefinition(arena, found.type, "methods", found.name, m.source),
            .value_field => |f| doc.typePartDefinition(arena, found.type, "value", found.name, f.source),
            .field => |f| if (f.source) |s| sourceDefinition(s) else null,
        };
    }

    /// Hover text for `x.name` naming a part of a type.
    fn describeTypePart(doc: *const Document, arena: Allocator, node: Node.Index) Allocator.Error!?[]const u8 {
        const found = doc.typePartAt(node) orelse return null;
        var w: std.Io.Writer.Allocating = .init(arena);
        const out = &w.writer;
        const doc_text = switch (found.part) {
            .init, .method => |m| blk: {
                const is_method = found.part == .method;
                out.print("```sdn\n({s}) {s}(", .{ if (is_method) "method" else "init", found.name }) catch return error.OutOfMemory;
                if (m.value == .function) {
                    const f = m.value.function;
                    // A method's first parameter is the value itself.
                    writeParams(arena, out, f, is_method) catch return error.OutOfMemory;
                    out.writeAll(")") catch return error.OutOfMemory;
                    if (f.returns) |r| out.print(" -> {s}", .{schema.describe(r)}) catch return error.OutOfMemory;
                } else out.writeAll(")") catch return error.OutOfMemory;
                break :blk m.doc;
            },
            .value_field, .field => |f| blk: {
                out.print("```sdn\n(field) {s}: {s}", .{ found.name, schema.describe(f.type) }) catch return error.OutOfMemory;
                break :blk f.doc;
            },
        };
        out.writeAll("\n```") catch return error.OutOfMemory;
        if (doc_text.len != 0) out.print("\n\n{s}", .{doc_text}) catch return error.OutOfMemory;
        if (found.type.name.len != 0) out.print("\n\nOf {s}.", .{found.type.name}) catch return error.OutOfMemory;
        return w.written();
    }

    fn findLibraryNamed(doc: *const Document, name: []const u8) ?*const Module {
        for (doc.libraries) |lib| if (std.mem.eql(u8, lib.name, name)) return lib.module;
        return null;
    }

    /// Where a member (or nested library) lives: its top-level library, the
    /// path inside it and the library that holds it.
    const Found = struct { top: []const u8, path: []const u8, owner: *const Module };

    fn find(doc: *const Document, arena: Allocator, member: ?*const Module.Member, library: ?*const Module) Allocator.Error!?Found {
        var path: std.ArrayList([]const u8) = .empty;
        for (doc.libraries) |top| {
            if (library != null and top.module == library.?) return .{ .top = top.name, .path = "", .owner = top.module };
            if (try search(arena, top.module, member, library, &path, 0)) |owner| {
                return .{ .top = top.name, .path = try std.mem.join(arena, ".", path.items), .owner = owner };
            }
        }
        return null;
    }

    fn search(
        arena: Allocator,
        lib: *const Module,
        member: ?*const Module.Member,
        library: ?*const Module,
        path: *std.ArrayList([]const u8),
        depth: usize,
    ) Allocator.Error!?*const Module {
        if (depth > 16) return null;
        for (lib.members.keys(), lib.members.values()) |name, *m| {
            try path.append(arena, name);
            if (member != null and m == member.?) return lib;
            if (m.value == .module) {
                if (library != null and m.value.module == library.?) return lib;
                if (try search(arena, m.value.module, member, library, path, depth + 1)) |owner| return owner;
            }
            _ = path.pop();
        }
        return null;
    }

    fn memberDefinition(doc: *const Document, arena: Allocator, member: *const Module.Member) Allocator.Error!?Definition {
        const found = try doc.find(arena, member, null) orelse return null;
        if (found.owner.source_path) |path| return .{ .file = .{ .path = path, .location = member.location } };
        return .{ .generated = .{ .library = found.top, .member = found.path } };
    }

    fn libraryDefinition(doc: *const Document, arena: Allocator, library: *const Module) Allocator.Error!?Definition {
        const found = try doc.find(arena, null, library) orelse return null;
        if (library.source_path) |path| {
            // A nested library: its name in the owner's file.
            if (found.path.len != 0) {
                const last = if (std.mem.lastIndexOfScalar(u8, found.path, '.')) |dot| found.path[dot + 1 ..] else found.path;
                if (found.owner.get(last)) |m| return .{ .file = .{ .path = path, .location = m.location } };
            }
            return .{ .file = .{ .path = path, .location = null } };
        }
        return .{ .generated = .{ .library = found.top, .member = found.path } };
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

        // An argument of a call: what the parameter allows (`.run("x", |`).
        if (path.len == 0 or (path[0] == '.' and isName(path[1..]))) {
            // `.run("x", .)` doesn't parse: look in a copy with a name after the dot.
            const typed_doc = if (doc.tree.errors.len != 0) try doc.patched(arena, end) orelse doc else doc;
            if (try typed_doc.argumentType(arena, start)) |t| {
                try typeValueCompletions(arena, t, path.len != 0, &list);
                return list.items;
            }
        }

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
            // Longer paths ending in what was typed: `m` -> `value.max`, `std.math.max`.
            if (path.len != 0) try doc.pathCompletions(arena, path, .{ .start = start, .end = end }, &list);
            return list.items;
        };

        const first_name = path[0 .. std.mem.indexOfScalar(u8, path, '.') orelse path.len];
        if (doc.paramAt(first_name, start) == null and doc.tree.errors.len != 0) {
            // `[q] => q.` doesn't parse, so the lambda is missing from the
            // tree: complete in a copy with a name after the dot.
            if (try doc.patched(arena, end)) |copy| if (copy.paramAt(first_name, start) != null) {
                try copy.memberPathCompletions(arena, path[0..last_dot], start, &list);
                return list.items;
            };
        }
        try doc.memberPathCompletions(arena, path[0..last_dot], start, &list);
        return list.items;
    }

    /// Completes the members of `path` (`a.b` in `a.b.`), typed at `start`.
    fn memberPathCompletions(doc: *const Document, arena: Allocator, path: []const u8, start: usize, list: *std.ArrayList(Completion)) Allocator.Error!void {
        var segments = std.mem.splitScalar(u8, path, '.');
        const first_name = segments.first();
        var place = if (doc.paramAt(first_name, start)) |param| doc.paramPlace(param, 0) else doc.placeOfName(first_name);
        while (segments.next()) |name| place = doc.memberPlace(place, name, 0);
        try doc.memberCompletions(arena, place, list);
    }

    /// The document parsed again with a placeholder name inserted at
    /// `offset`, without evaluating it. Null if it still doesn't parse there.
    fn patched(doc: *const Document, arena: Allocator, offset: usize) Allocator.Error!?*const Document {
        const text = try std.mem.concatWithSentinel(arena, u8, &.{ doc.source[0..offset], "_", doc.source[offset..] }, 0);
        const copy = try arena.create(Document);
        copy.* = doc.*;
        copy.source = text;
        const tree = try arena.create(Ast);
        tree.* = try Ast.parse(arena, text);
        copy.tree = tree;
        const sema = try arena.create(Sema);
        sema.* = try Sema.analyze(arena, tree, .{ .libraries = doc.libraries });
        copy.sema = sema;
        copy.result = null;
        copy.parents = try arena.alloc(Node.Index, copy.tree.nodes.len);
        @memset(copy.parents, no_parent);
        copy.parents[0] = 0;
        copy.setParents(0);
        // Evaluated for the types of lambda parameters.
        if (copy.tree.errors.len == 0) copy.result = try Eval.evaluate(arena, tree, sema, .{ .libraries = doc.libraries });
        return copy;
    }

    /// Paths of two or more names whose last name starts with `prefix`:
    /// fields of the document's objects and members of libraries. Libraries
    /// that aren't imported yet get a `use` added.
    fn pathCompletions(doc: *const Document, arena: Allocator, prefix: []const u8, replace: Loc, list: *std.ArrayList(Completion)) Allocator.Error!void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var path: std.ArrayList([]const u8) = .empty;

        // The document: root fields and root `use` bindings, through object
        // literals, and aliases like `use math: std.math` (`math.max`).
        for (doc.tree.rootItems()) |item| {
            const tag_ = doc.tag(item);
            if (tag_ != .field and tag_ != .use) continue;
            const value = doc.data(item).lhs;
            if (value == 0) continue;
            try path.append(arena, doc.tree.identifierName(doc.declName(item)));
            defer _ = path.pop();
            if (doc.tag(value) == .object) {
                try doc.objectPaths(arena, value, prefix, replace, &path, &seen, list);
            } else if (tag_ == .use) switch (doc.resolvePlace(.{ .decl = item }, 0)) {
                .object => |object| try doc.objectPaths(arena, object, prefix, replace, &path, &seen, list),
                .module => |lib| try libraryPaths(arena, lib, prefix, replace, &path, &seen, list, null, 0),
                else => {},
            };
        }

        // Libraries, imported or not.
        const import = doc.importOffset();
        for (doc.libraries) |lib| {
            const imported = for (doc.tree.rootItems()) |item| {
                if (doc.tag(item) == .use and doc.data(item).lhs == 0 and
                    std.mem.eql(u8, doc.tree.identifierName(doc.declName(item)), lib.name)) break true;
            } else false;
            const import_text: ?[]const u8 = if (imported) null else blk: {
                const needs_newline = import == doc.source.len and doc.source.len != 0 and doc.source[doc.source.len - 1] != '\n';
                break :blk try std.fmt.allocPrint(arena, "{s}use {s}\n", .{ if (needs_newline) "\n" else "", lib.name });
            };
            try path.append(arena, lib.name);
            defer _ = path.pop();
            try libraryPaths(arena, lib.module, prefix, replace, &path, &seen, list, if (import_text) |t| .{ .offset = import, .text = t } else null, 0);
        }
    }

    fn objectPaths(
        doc: *const Document,
        arena: Allocator,
        object: Node.Index,
        prefix: []const u8,
        replace: Loc,
        path: *std.ArrayList([]const u8),
        seen: *std.StringHashMapUnmanaged(void),
        list: *std.ArrayList(Completion),
    ) Allocator.Error!void {
        if (path.items.len > 8) return;
        for (doc.tree.containerItems(object)) |item| {
            // `use` bindings inside objects are private.
            if (doc.tag(item) != .field) continue;
            const name = doc.tree.identifierName(doc.mainToken(item));
            try path.append(arena, name);
            defer _ = path.pop();
            if (startsWithIgnoreCase(name, prefix)) {
                const full = try std.mem.join(arena, ".", path.items);
                if (!(try seen.getOrPut(arena, full)).found_existing) {
                    var completion = try doc.declCompletion(arena, item);
                    completion.label = full;
                    completion.filter_text = name;
                    completion.replace = replace;
                    completion.insert_text = full;
                    // A field holding a function is called.
                    if (completion.snippet) if (doc.result) |result| if (result.declValue(item)) |value| {
                        completion.insert_text = try callInsert(arena, full, value.resolved().function);
                    };
                    try list.append(arena, completion);
                }
            }
            const value = doc.data(item).lhs;
            if (doc.tag(value) == .object) try doc.objectPaths(arena, value, prefix, replace, path, seen, list);
        }
    }

    fn libraryPaths(
        arena: Allocator,
        lib: *const Module,
        prefix: []const u8,
        replace: Loc,
        path: *std.ArrayList([]const u8),
        seen: *std.StringHashMapUnmanaged(void),
        list: *std.ArrayList(Completion),
        import: @FieldType(Completion, "import"),
        depth: usize,
    ) Allocator.Error!void {
        if (depth > 8) return;
        for (lib.members.keys(), lib.members.values()) |name, member| {
            try path.append(arena, name);
            defer _ = path.pop();
            if (startsWithIgnoreCase(name, prefix)) {
                const full = try std.mem.join(arena, ".", path.items);
                if (!(try seen.getOrPut(arena, full)).found_existing) {
                    try list.append(arena, .{
                        .label = full,
                        .kind = switch (member.value) {
                            .function => .function,
                            .module => .module,
                            .unit => .unit,
                            else => .constant,
                        },
                        .detail = member.value.kindName(),
                        .documentation = member.doc,
                        .filter_text = name,
                        .replace = replace,
                        .insert_text = if (member.value == .function) try callInsert(arena, full, member.value.function) else full,
                        .snippet = member.value == .function,
                        .import = import,
                    });
                }
            }
            if (member.value == .module) try libraryPaths(arena, member.value.module, prefix, replace, path, seen, list, import, depth + 1);
        }
    }

    /// Where a new `use name` goes: after the last `use name` import, else
    /// before the first `use` directive (`use std.library{ ... }`), else after
    /// the `//!` doc comments.
    fn importOffset(doc: *const Document) usize {
        var last_import: ?Node.Index = null;
        var first_directive: ?Node.Index = null;
        for (doc.tree.rootItems()) |item| switch (doc.tag(item)) {
            .use => if (doc.data(item).lhs == 0) {
                last_import = item;
            },
            .use_directive => if (first_directive == null) {
                first_directive = item;
            },
            else => {},
        };
        if (last_import) |item| return lineEnd(doc.source, doc.tokenLoc(doc.tree.lastToken(item)).end);
        if (first_directive) |item| {
            const first = doc.tree.firstDocComment(item) orelse doc.tree.firstToken(item);
            return lineStart(doc.source, doc.tokenLoc(first).start);
        }
        var token: TokenIndex = 0;
        var offset: usize = 0;
        while (doc.tree.tokenTag(token) == .container_doc_comment) : (token += 1) {
            offset = lineEnd(doc.source, doc.tokenLoc(token).end);
        }
        return offset;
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
                .insert_text = if (is_object) try std.fmt.allocPrint(arena, "{s}{{$0}}", .{try snippetEscape(arena, f.name)}) else try std.fmt.allocPrint(arena, "{s}: ", .{f.name}),
                .snippet = is_object,
            });
        }
        return true;
    }

    /// Values allowed for the field `name` in `container`: enum literals,
    /// union fields without payload, bools, null.
    fn valueCompletions(doc: *const Document, arena: Allocator, container: Node.Index, name: []const u8, has_dot: bool, list: *std.ArrayList(Completion)) Allocator.Error!void {
        const t = fieldType(try doc.expectedType(arena, container) orelse return, name) orelse return;
        try typeValueCompletions(arena, t, has_dot, list);
    }

    /// The parameter type of the call argument starting at `offset`:
    /// `std.schema(|)`, `f(1, |)`.
    fn argumentType(doc: *const Document, arena: Allocator, offset: usize) Allocator.Error!?*const Type {
        var before = offset;
        while (before > 0 and std.ascii.isWhitespace(doc.source[before - 1])) before -= 1;
        if (before == 0 or (doc.source[before - 1] != '(' and doc.source[before - 1] != ',')) return null;
        const starts = doc.tree.tokens.items(.start);
        // The innermost call whose parentheses contain `offset`.
        var best: ?Node.Index = null;
        for (doc.tree.nodes.items(.tag), 0..) |node_tag, i| {
            if (node_tag != .call) continue;
            const node: Node.Index = @intCast(i);
            const c = doc.tree.extraData(doc.data(node).rhs, Node.Call);
            const open = starts[doc.mainToken(node)];
            if (open >= offset or starts[c.r_paren] < offset) continue;
            if (best == null or open > starts[doc.mainToken(best.?)]) best = node;
        }
        const call = best orelse return null;
        const c = doc.tree.extraData(doc.data(call).rhs, Node.Call);
        // Directly inside the parentheses, not in an object or list there.
        var depth: usize = 0;
        for (doc.source[starts[doc.mainToken(call)] + 1 .. before]) |ch| switch (ch) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            else => {},
        };
        if (depth != 0) return null;
        var index: usize = 0;
        for (doc.tree.extraRange(c.args_start, c.args_end)) |arg| {
            if (starts[doc.tree.firstToken(arg)] < offset) index += 1;
        }
        // The argument being typed starts at `offset` and isn't counted.
        // `.run(...)`: an init of the expected type.
        if (doc.tag(doc.data(call).lhs) == .enum_literal) return doc.declParamType(arena, call, index);
        return doc.paramType(arena, doc.data(call).lhs, index);
    }

    fn typeValueCompletions(arena: Allocator, t: *const Type, has_dot: bool, list: *std.ArrayList(Completion)) Allocator.Error!void {
        if (t.kind == .optional and !has_dot) try list.append(arena, .{ .label = "null", .kind = .keyword });
        const prefix = if (has_dot) "" else ".";
        switch (unwrapOptional(t).kind) {
            .@"enum" => |names| for (names) |n| {
                try list.append(arena, .{ .label = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, n }), .kind = .enum_member });
            },
            // `.none` for a field without payload, `.num(5)` for the others.
            .@"union" => |union_fields| if (t.explicit) for (union_fields) |f| {
                if (f.type.kind == .void) {
                    try list.append(arena, .{ .label = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, f.name }), .kind = .enum_member, .documentation = f.doc });
                } else try list.append(arena, .{
                    .label = try std.fmt.allocPrint(arena, "{s}{s}(", .{ prefix, f.name }),
                    .kind = .field,
                    .detail = schema.describe(f.type),
                    .documentation = f.doc,
                    .insert_text = try std.fmt.allocPrint(arena, "{s}{s}($0)", .{ prefix, f.name }),
                    .snippet = true,
                });
            },
            .bool => if (!has_dot) {
                try list.append(arena, .{ .label = "true", .kind = .keyword });
                try list.append(arena, .{ .label = "false", .kind = .keyword });
            },
            else => {},
        }
        // Inits: `.file(`, `.default`; a union chosen by the value has the
        // inits of its fields' types (and their enum literals), an opaque
        // type those of the types it converts from.
        const target = unwrapOptional(t);
        var sources: std.ArrayList(*const Type) = .empty;
        if (target.isImplicitUnion()) {
            for (target.kind.@"union") |f| try sources.append(arena, f.type);
        } else try sources.append(arena, target);
        var i: usize = 0;
        while (i < sources.items.len) : (i += 1) {
            const source = sources.items[i];
            if (source.kind == .@"opaque") for (source.kind.@"opaque".coercions) |c| {
                if (c.kind != .from) continue;
                for (sources.items) |seen| {
                    if (seen == c.type) break;
                } else try sources.append(arena, c.type);
            };
        }
        for (sources.items) |source_type| {
            const source: Type.Field = .{ .name = "", .type = source_type };
            if (target.isImplicitUnion() and source.type.kind == .@"enum") for (source.type.kind.@"enum") |n| {
                try list.append(arena, .{ .label = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, n }), .kind = .enum_member, .detail = schema.describe(source.type) });
            };
            for (source.type.decls) |init_member| {
                const is_function = init_member.value == .function;
                try list.append(arena, .{
                    .label = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ prefix, init_member.name, if (is_function) "(" else "" }),
                    .kind = if (is_function) .function else .constant,
                    .detail = schema.describe(source.type),
                    .documentation = init_member.doc,
                    // `.file($0)`, or `.options{$0}` for an init taking an object.
                    .insert_text = if (is_function) try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, try callInsert(arena, init_member.name, init_member.value.function) }) else null,
                    .snippet = is_function,
                });
            }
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
            try list.append(arena, .{ .label = lib.name, .kind = .module, .detail = "library", .documentation = lib.module.doc });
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
            .snippet = insert != null,
        };
    }

    /// Something whose members can be listed.
    const Place = union(enum) {
        none,
        /// A `field` or `use` node.
        decl: Node.Index,
        object: Node.Index,
        module: *const Module,
        value: Value,
        /// A list or string: only methods.
        methods: methods_mod.Receiver,
        /// A struct type, for values only known later.
        type: *const Type,
    };

    /// The parameter `name` of the innermost lambda around `offset`.
    fn paramAt(doc: *const Document, name: []const u8, offset: usize) ?Node.Index {
        const starts = doc.tree.tokens.items(.start);
        var best: ?Node.Index = null;
        var best_start: usize = 0;
        for (doc.tree.nodes.items(.tag), 0..) |t, i| {
            if (t != .lambda_param) continue;
            const param: Node.Index = @intCast(i);
            if (!std.mem.eql(u8, doc.tree.identifierName(doc.mainToken(param)), name)) continue;
            const lambda = doc.parents[param];
            // Parts the parser dropped after a syntax error.
            if (lambda == no_parent) continue;
            const lambda_start = starts[doc.tree.firstToken(lambda)];
            const lambda_end = doc.tree.tokens.items(.end)[doc.tree.lastToken(lambda)];
            if (offset < lambda_start or offset > lambda_end) continue;
            if (best == null or lambda_start > best_start) {
                best = param;
                best_start = lambda_start;
            }
        }
        return best;
    }

    fn placeOfName(doc: *const Document, name: []const u8) Place {
        for (doc.tree.rootItems()) |item| {
            if (doc.tag(item) == .field and std.mem.eql(u8, doc.tree.identifierName(doc.mainToken(item)), name)) return .{ .decl = item };
        }
        for (doc.tree.nodes.items(.tag), 0..) |t, i| {
            if (t == .use and std.mem.eql(u8, doc.tree.identifierName(doc.declName(@intCast(i))), name)) return .{ .decl = @intCast(i) };
        }
        if (doc.findLibrary(name)) |lib| return .{ .module = lib };
        return .none;
    }

    /// Follows declarations and paths to an object node, a library or a value.
    fn resolvePlace(doc: *const Document, place: Place, depth: usize) Place {
        if (depth > 32) return .none;
        switch (place) {
            .decl => |decl| {
                const value = doc.data(decl).lhs;
                if (value == 0) return if (doc.findLibrary(doc.tree.identifierName(doc.declName(decl)))) |lib| .{ .module = lib } else .none;
                const from_source = doc.placeOfExpr(value, depth + 1);
                if (from_source != .none) return from_source;
                if (doc.result) |result| if (result.declValue(decl)) |v| return placeOfValue(v);
                // `.file(...)`: what the init of the expected type returns,
                // also while the document doesn't parse or evaluate.
                return doc.initPlace(value);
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
                .module => |lib| .{ .module = lib },
                .param => |param| doc.paramPlace(param, depth + 1),
                .none => .none,
            },
            .list => .{ .methods = .list },
            .string, .multiline_string, .raw_string => .{ .methods = .string },
            // What the function returns, as far as it is declared.
            .call, .call_object => blk: {
                const function = doc.calleeFunction(doc.data(expr).lhs) orelse break :blk .none;
                break :blk placeOfType(function.returns orelse break :blk .none);
            },
            else => .none,
        };
    }

    /// What a lambda parameter holds, from where the lambda is used:
    /// in `people.map([p] => p.name)`, `p` is an item of `people`.
    fn paramPlace(doc: *const Document, param: Node.Index, depth: usize) Place {
        if (depth > 32) return .none;
        // What it held when the lambda was called.
        if (doc.paramValue(param)) |value| {
            const place = placeOfValue(value.resolved());
            if (place != .none) return place;
        }
        const lambda = doc.parents[param];
        if (lambda == no_parent) return .none;
        if (doc.tag(lambda) == .lambda_variadic) return .{ .methods = .list };
        const call = doc.parents[lambda];
        if (call == no_parent or doc.tag(call) != .call) return .none;
        const callee = doc.data(call).lhs;
        if (doc.tag(callee) != .field_access) return .none;
        const name = doc.tree.identifierName(doc.data(callee).rhs);
        if (methods_mod.find(.list, name) == null or doc.data(param).rhs != 0) return .none;
        return doc.itemPlace(doc.data(callee).lhs, depth + 1);
    }

    /// The place of the items of the list `expr`.
    fn itemPlace(doc: *const Document, expr: Node.Index, depth: usize) Place {
        if (depth > 32) return .none;
        switch (doc.tag(expr)) {
            .list => {
                const items = doc.tree.containerItems(expr);
                return if (items.len == 0) .none else doc.placeOfExpr(items[0], depth + 1);
            },
            .grouped_expression, .use_expr => return doc.itemPlace(doc.data(expr).lhs, depth + 1),
            .identifier, .field_access => switch (doc.sema.targets[expr]) {
                .field, .use => |decl| {
                    const value = doc.data(decl).lhs;
                    if (value != 0) {
                        const from_source = doc.itemPlace(value, depth + 1);
                        if (from_source != .none) return from_source;
                    }
                    if (doc.result) |result| if (result.declValue(decl)) |v| {
                        const list = v.resolved();
                        if (list == .list and list.list.len > 0) return placeOfValue(list.list[0].resolved());
                    };
                    return .none;
                },
                .member => |m| return if (m.value == .list and m.value.list.len > 0) placeOfValue(m.value.list[0]) else .none,
                else => return .none,
            },
            // Methods that keep the items: `people.filter(...).sortBy(...)`.
            .call => {
                const callee = doc.data(expr).lhs;
                if (doc.tag(callee) != .field_access) return .none;
                const name = doc.tree.identifierName(doc.data(callee).rhs);
                for ([_][]const u8{ "filter", "sort", "sortBy", "reverse" }) |keeps| {
                    if (std.mem.eql(u8, name, keeps)) return doc.itemPlace(doc.data(callee).lhs, depth + 1);
                }
                return .none;
            },
            else => return .none,
        }
    }

    /// The place of an init call (`.file(...)`, `.default`) from the type
    /// expected where it stands.
    fn initPlace(doc: *const Document, node: Node.Index) Place {
        const literal = switch (doc.tag(node)) {
            .call, .call_object => doc.data(node).lhs,
            .enum_literal => node,
            else => return .none,
        };
        if (doc.tag(literal) != .enum_literal) return .none;
        // Expected types are small; a fixed buffer is enough.
        var buffer: [16 * 1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buffer);
        const expected = (doc.expectedType(fba.allocator(), node) catch return .none) orelse return .none;
        const t = unwrapOptional(expected);
        const init_member = t.findInitDecl(doc.tree.identifierName(doc.mainToken(literal) + 1)) orelse return .none;
        return switch (init_member.value) {
            .function => |f| placeOfType(f.returns orelse return .none),
            else => |v| placeOfValue(v),
        };
    }

    fn placeOfValue(value: Value) Place {
        return switch (value) {
            .module => |lib| .{ .module = lib },
            .object => .{ .value = value },
            .list => .{ .methods = .list },
            .string => .{ .methods = .string },
            .unknown => |t| placeOfType(t),
            .@"opaque" => |o| .{ .type = o.typePtr() },
            else => .none,
        };
    }

    /// A value only known later, of type `t`.
    fn placeOfType(t: *const Type) Place {
        return switch (t.kind) {
            .@"struct", .@"opaque" => .{ .type = t },
            .list => .{ .methods = .list },
            .string => .{ .methods = .string },
            .optional => |child| placeOfType(child),
            else => .none,
        };
    }

    fn memberPlace(doc: *const Document, place: Place, name: []const u8, depth: usize) Place {
        if (depth > 32) return .none;
        switch (doc.resolvePlace(place, 0)) {
            .object => |object| for (doc.tree.containerItems(object)) |item| {
                if (doc.tag(item) == .field and std.mem.eql(u8, doc.tree.identifierName(doc.mainToken(item)), name)) return .{ .decl = item };
            },
            .module => |lib| {
                if (lib.get(name)) |m| return placeOfValue(m.value);
                if (lib.value) |own| return doc.memberPlace(placeOfValue(own), name, depth + 1);
            },
            .value => |value| if (value == .object) for (value.object) |f| {
                if (std.mem.eql(u8, f.name, name)) return placeOfValue(f.value);
            },
            .type => |t| switch (t.kind) {
                .@"struct" => |fields| for (fields) |f| {
                    if (std.mem.eql(u8, f.name, name)) return placeOfType(f.type);
                },
                // A method's result, or a field of the value view.
                .@"opaque" => |*info| {
                    if (info.findMethod(name)) |m| {
                        if (m.value == .function) if (m.value.function.returns) |r| return placeOfType(r);
                        return .none;
                    }
                    if (info.value_type) |vt| return doc.memberPlace(placeOfType(vt), name, depth + 1);
                },
                else => {},
            },
            .decl, .none, .methods => {},
        }
        return .none;
    }

    fn memberCompletions(doc: *const Document, arena: Allocator, place: Place, list: *std.ArrayList(Completion)) Allocator.Error!void {
        switch (doc.resolvePlace(place, 0)) {
            .object => |object| {
                for (doc.tree.containerItems(object)) |item| {
                    // `use` bindings are private.
                    if (doc.tag(item) == .field) try list.append(arena, try doc.declCompletion(arena, item));
                }
                try methodCompletions(arena, .object, list);
            },
            .methods => |receiver| try methodCompletions(arena, receiver, list),
            .type => |t| switch (t.kind) {
                .@"struct" => |fields| {
                    for (fields) |f| {
                        try list.append(arena, .{ .label = f.name, .kind = .field, .detail = schema.describe(f.type), .documentation = f.doc });
                    }
                    try methodCompletions(arena, .object, list);
                },
                // Methods of the type, then what the value view has.
                .@"opaque" => |*info| {
                    for (info.methods) |m| {
                        const function = if (m.value == .function) m.value.function else null;
                        try list.append(arena, .{
                            .label = m.name,
                            .kind = .function,
                            .detail = "method",
                            .documentation = m.doc,
                            .insert_text = if (function) |f| try callInsert(arena, m.name, f) else null,
                            .snippet = function != null,
                        });
                    }
                    if (info.value_type) |vt| try doc.memberCompletions(arena, placeOfType(vt), list);
                },
                else => {},
            },
            .module => |lib| {
                for (lib.members.keys(), lib.members.values()) |name, member| {
                    try list.append(arena, .{
                        .label = name,
                        .kind = switch (member.value) {
                            .function => .function,
                            .module => .module,
                            .unit => .unit,
                            else => .constant,
                        },
                        .detail = member.value.kindName(),
                        .documentation = member.doc,
                        .insert_text = if (member.value == .function) try callInsert(arena, name, member.value.function) else null,
                        .snippet = member.value == .function,
                    });
                }
                if (lib.value) |own| try doc.memberCompletions(arena, placeOfValue(own), list);
            },
            .value => |value| if (value == .object) {
                for (value.object) |f| {
                    try list.append(arena, .{ .label = f.name, .kind = .field, .detail = f.value.kindName() });
                }
                try methodCompletions(arena, .object, list);
            },
            .decl, .none => {},
        }
    }

    fn methodCompletions(arena: Allocator, receiver: methods_mod.Receiver, list: *std.ArrayList(Completion)) Allocator.Error!void {
        for (methods_mod.all(receiver)) |method| {
            const function: @import("Value.zig").Function = .{ .call = undefined, .params = method.params, .returns = method.returns };
            try list.append(arena, .{
                .label = method.name,
                .kind = .function,
                .detail = "method",
                .documentation = method.doc,
                .insert_text = try callInsert(arena, method.name, &function),
                .snippet = true,
            });
        }
    }
};

/// `an integer`, `an object { name, age }` or the type of a value only
/// known later.
fn describeValue(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    switch (value.resolved()) {
        .object => |fields| for (fields, 0..) |f, i| {
            try names.appendSlice(arena, if (i == 0) " { " else ", ");
            try names.appendSlice(arena, f.name);
        },
        .unknown => |t| if (t.kind == .@"struct") for (t.kind.@"struct", 0..) |f, i| {
            try names.appendSlice(arena, if (i == 0) " { " else ", ");
            try names.print(arena, "{s}: {s}", .{ f.name, schema.describe(f.type) });
        },
        else => {},
    }
    if (names.items.len != 0) try names.appendSlice(arena, " }");
    const kind = switch (value.resolved()) {
        .unknown => |t| schema.describe(t),
        else => |v| v.kindName(),
    };
    return std.fmt.allocPrint(arena, "{s}{s}", .{ kind, names.items });
}

/// The type of argument `index` of a call of `function`: a parameter or,
/// after them, `rest`.
fn argType(function: *const @import("Value.zig").Function, index: usize) ?*const Type {
    const params = function.params orelse &.{};
    if (index < params.len) return params[index];
    return function.rest;
}

/// `string, int, Source...` (`…` if not declared). `skip_first` for methods,
/// whose first parameter is the value. With an arena, unions chosen by the
/// value show their field types.
fn writeParams(arena: ?Allocator, w: *std.Io.Writer, function: *const @import("Value.zig").Function, skip_first: bool) (std.Io.Writer.Error || Allocator.Error)!void {
    // Without an arena, union descriptions fit a small buffer.
    var buffer: [512]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    return writeParamsWith(arena orelse fixed.allocator(), w, function, skip_first) catch |err| switch (err) {
        error.OutOfMemory => if (arena != null) error.OutOfMemory else writeParamsWith(null, w, function, skip_first),
        else => |e| e,
    };
}

fn writeParamsWith(arena: ?Allocator, w: *std.Io.Writer, function: *const @import("Value.zig").Function, skip_first: bool) (std.Io.Writer.Error || Allocator.Error)!void {
    const all = function.params orelse if (function.rest == null) return w.writeAll("…") else &.{};
    const params = if (skip_first and all.len > 0) all[1..] else all;
    for (params, 0..) |p, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll(if (arena) |a| try schema.describeAlloc(a, p) else schema.describe(p));
    }
    if (function.rest) |r| {
        if (params.len != 0) try w.writeAll(", ");
        const text = if (arena) |a| try schema.describeAlloc(a, r) else schema.describe(r);
        // `(string or Source)...`
        if (r.isImplicitUnion() and r.name.len == 0) try w.print("({s})...", .{text}) else try w.print("{s}...", .{text});
    }
}

/// How a function is called: `name{` if it takes a single object, else `name(`.
/// A snippet with the closing bracket and the cursor before it:
/// `name{$0}` if it takes a single object, else `name($0)`.
fn callInsert(arena: Allocator, name: []const u8, function: *const @import("Value.zig").Function) Allocator.Error![]const u8 {
    const takes_object = if (function.params) |params| params.len == 1 and switch (unwrapType(params[0]).kind) {
        .@"struct", .map => true,
        else => false,
    } else false;
    return std.fmt.allocPrint(arena, "{s}{s}", .{ try snippetEscape(arena, name), if (takes_object) "{$0}" else "($0)" });
}

/// Escapes `$`, `}` and `\` for snippet text.
fn snippetEscape(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, text, "$}\\") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (c == '$' or c == '}' or c == '\\') try out.append(arena, '\\');
        try out.append(arena, c);
    }
    return out.items;
}

fn unwrapType(t: *const Type) *const Type {
    return switch (t.kind) {
        .optional => |inner| inner,
        else => t,
    };
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

/// The offset after the newline that ends the line containing `offset`.
fn lineEnd(source: []const u8, offset: usize) usize {
    const newline = std.mem.indexOfScalarPos(u8, source, offset, '\n') orelse return source.len;
    return newline + 1;
}

fn lineStart(source: []const u8, offset: usize) usize {
    const newline = std.mem.lastIndexOfScalar(u8, source[0..offset], '\n') orelse return 0;
    return newline + 1;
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
        .@"union" => |u| {
            try w.print(".{s}", .{u.name});
            if (u.val.* != .null) {
                try w.writeAll("(");
                try writePreview(w, u.val.*, depth + 1);
                try w.writeAll(")");
            }
        },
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
            // Without an arena, nothing is allocated.
            writeParams(null, w, f, false) catch |err| switch (err) {
                error.OutOfMemory => unreachable,
                error.WriteFailed => return error.WriteFailed,
            };
            try w.writeAll(")");
            if (f.returns) |r| try w.print(" -> {s}", .{schema.describe(r)});
        },
        .module => |lib| if (lib.value) |own| try writePreview(w, own, depth) else try w.writeAll("library"),
        // Units declared with `lib.unit` get their name only when the library is loaded.
        .unit => |u| if (u.name.len != 0) try w.print("unit {s} ({s})", .{ u.name, u.dimension }) else try w.print("unit ({s})", .{u.dimension}),
        .init_call => |call| try w.print(".{s}(…)", .{call.name}),
        .@"opaque" => |o| try w.print("{s}", .{if (o.typePtr().name.len != 0) o.typePtr().name else "opaque"}),
        .type => |t| try w.print("type: {s}", .{schema.describe(t)}),
        .field_type => |f| {
            try w.print("type: {s}, default ", .{schema.describe(f.type)});
            try writePreview(w, f.default.?.*, depth + 1);
        },
        .unknown => |t| try w.print("{s} (known when the program runs)", .{schema.describe(t)}),
    }
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const stdlib = @import("stdlib.zig");

const TestDoc = struct {
    lib: Module,
    doc: *Document,
    arena: std.heap.ArenaAllocator,

    fn init(t: *TestDoc, source: []const u8) !void {
        t.lib = try stdlib.createStdLibrary(testing.allocator);
        t.arena = .init(testing.allocator);
        const libs = try t.arena.allocator().dupe(Module.Named, &.{.{ .name = "std", .module = &t.lib }});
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
    const def = (try t.doc.definition(a, ref)).?.local;
    try testing.expectEqualStrings("name", t.doc.source[def.start..def.end]);
    const pi = (try t.doc.hover(a, t.offsetOf("pi"))).?;
    try testing.expect(std.mem.startsWith(u8, pi, "```sdn\npi: 3.14159"));
    // `pi` lives in std, which has no file: it is generated.
    const pi_def = (try t.doc.definition(a, t.offsetOf("pi"))).?.generated;
    try testing.expectEqualStrings("std", pi_def.library);
    try testing.expectEqualStrings("math.pi", pi_def.member);
}

test "completion of lambda parameters" {
    var t: TestDoc = undefined;
    try t.init(
        \\use people: [{ name: "bo", age: 3 }]
        \\a: people.filter([p] => p.age > 1).map([q] => q.)
        \\c: people.map([r] => r.name)
        \\b: [x] => x.
    );
    defer t.deinit();
    const a = t.arena.allocator();
    var labels: std.ArrayList(u8) = .empty;
    for (try t.doc.completions(a, t.offsetOf("q.)") + 2)) |item| try labels.print(a, "{s} ", .{item.label});
    try testing.expectEqualStrings("name age keys values fields ", labels.items);
    // Unknown where the lambda is used: nothing to offer.
    try testing.expectEqual(@as(usize, 0), (try t.doc.completions(a, t.offsetOf("x.") + 2)).len);
    // Hover and go to definition of a parameter.
    try testing.expect(std.mem.indexOf(u8, (try t.doc.hover(a, t.offsetOf("r.name"))).?, "(parameter) r") != null);
    const def = (try t.doc.definition(a, t.offsetOf("r.name"))).?;
    try testing.expectEqual(t.offsetOf("r] =>"), def.local.start);
    // Lambda parameters are highlighted as parameters.
    var found = false;
    for (try t.doc.semanticTokens(a)) |token| {
        if (token.type == .parameter) found = true;
    }
    try testing.expect(found);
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
    try testing.expectEqualStrings("name version keys values fields ", try labels(a, try t.doc.completions(a, t.offsetOf("meta.\n") + 5)));
    try testing.expectEqualStrings("name version keys values fields ", try labels(a, try t.doc.completions(a, t.offsetOf("alias.\n") + 6)));
    try testing.expectEqualStrings("pi e pow sqrt abs min max ", try labels(a, try t.doc.completions(a, t.offsetOf("math.\n") + 5)));
    try testing.expectEqualStrings("name version keys values fields ", try labels(a, try t.doc.completions(a, t.offsetOf("meta.\"") + 5)));
    const top = try labels(a, try t.doc.completions(a, t.offsetOf("alias")));
    for ([_][]const u8{ "meta ", "alias ", "std ", "hidden ", "switch " }) |name| {
        try testing.expect(std.mem.indexOf(u8, top, name) != null);
    }
}

test "schema problems are diagnostics" {
    var t: TestDoc = undefined;
    t.lib = try stdlib.createStdLibrary(testing.allocator);
    defer t.lib.deinit(testing.allocator);
    var types_lib = try schema.createTypesLibrary(testing.allocator);
    defer types_lib.deinit(testing.allocator);
    t.arena = .init(testing.allocator);
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const libs: []const Module.Named = &.{ .{ .name = "std", .module = &t.lib }, .{ .name = "types", .module = &types_lib } };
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
    t.lib = try stdlib.createStdLibrary(testing.allocator);
    defer t.lib.deinit(testing.allocator);
    var types_lib = try schema.createTypesLibrary(testing.allocator);
    defer types_lib.deinit(testing.allocator);
    t.arena = .init(testing.allocator);
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const libs: []const Module.Named = &.{ .{ .name = "std", .module = &t.lib }, .{ .name = "types", .module = &types_lib } };
    var message: []const u8 = "";
    const s = try schema.load(a,
        \\use types
        \\/// The display name.
        \\name: types.string
        \\port: types.int orelse 80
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
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{ .libraries = &.{.{ .name = "std", .module = &std_lib }}, .builtins_by_use = true };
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
    try testing.expectEqualStrings("params:  rest:  doc:  is:  ", try labels(a, try doc.completions(a, inside)));
    // Hover shows the option's doc.
    const hover_text = (try doc.hover(a, std.mem.indexOf(u8, source, "returns").?)).?;
    try testing.expect(std.mem.indexOf(u8, hover_text, "The result type.") != null);
    // Functions taking one object complete with `{`, others with `(`.
    const members = try labels(a, try doc.completions(a, std.mem.indexOf(u8, source, "lib.").? + 4));
    try testing.expectEqualStrings("function{$0} unit{$0} module{$0} opaque{$0} self opaque_constant ", members);

    // Refining a type: its options.
    const refine_source = "use types\nport: types.int{  }\n";
    const refine_doc = try Document.init(testing.allocator, refine_source, options);
    defer refine_doc.deinit();
    try testing.expectEqualStrings("doc:  min:  max:  ", try labels(a, try refine_doc.completions(a, std.mem.indexOf(u8, refine_source, "int{ ").? + 5)));

    // Values of a known type: `is: ` expects a function.
    const run_source = "use lib\nf: lib.function{ is: }\n";
    const run_doc = try Document.init(testing.allocator, run_source, options);
    defer run_doc.deinit();
    try testing.expect(std.mem.startsWith(u8, try labels(a, try run_doc.completions(a, std.mem.indexOf(u8, run_source, "is: ").? + 4)), "null "));

    // A document: `std.schema(...)` and `std.library{ ... }`.
    const config_source = "use std.\n";
    const config_doc = try Document.init(testing.allocator, config_source, options);
    defer config_doc.deinit();
    const std_members = try labels(a, try config_doc.completions(a, "use std.".len));
    try testing.expect(std.mem.indexOf(u8, std_members, "schema($0) ") != null);
    try testing.expect(std.mem.indexOf(u8, std_members, "library{$0} ") != null);
    const schema_source = "use std.schema()\n";
    const schema_doc = try Document.init(testing.allocator, schema_source, options);
    defer schema_doc.deinit();
    try testing.expect(std.mem.startsWith(u8, try labels(a, try schema_doc.completions(a, "use std.schema(".len)), ".file($0) "));
    const libs_source = "use std.library{ tools: }\n";
    const libs_doc = try Document.init(testing.allocator, libs_source, options);
    defer libs_doc.deinit();
    try testing.expect(std.mem.startsWith(u8, try labels(a, try libs_doc.completions(a, std.mem.indexOf(u8, libs_source, "tools: ").? + 7)), ".file($0) "));

    const math_source = "use std\nx: std.math.\n";
    const math_doc = try Document.init(testing.allocator, math_source, options);
    defer math_doc.deinit();
    try testing.expect(std.mem.indexOf(u8, try labels(a, try math_doc.completions(a, math_source.len - 1)), "pow($0) ") != null);
}

test "types of lambda parameters" {
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{ .libraries = &.{.{ .name = "std", .module = &std_lib }}, .builtins_by_use = true };
    const labels = struct {
        fn labels(alloc: Allocator, items: []const Completion) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (items) |item| try out.print(alloc, "{s} ", .{item.label});
            return out.items;
        }
    }.labels;

    // `run` of a library function: the types come from `params`.
    const lib_source =
        \\use lib, use types
        \\screen: lib.function{
        \\  params: [types.struct{ name: types.string, size: types.int }],
        \\  returns: types.string,
        \\  is: [obj] => "Hi, $obj.name",
        \\}
        \\
    ;
    const lib_doc = try Document.init(testing.allocator, lib_source, options);
    defer lib_doc.deinit();
    const obj_hover = (try lib_doc.hover(a, std.mem.indexOf(u8, lib_source, "obj]").?)).?;
    try testing.expect(std.mem.indexOf(u8, obj_hover, "(parameter) obj: an object { name: a string, size: an integer }") != null);
    const lambda_hover = (try lib_doc.hover(a, std.mem.indexOf(u8, lib_source, "=>").?)).?;
    try testing.expect(std.mem.indexOf(u8, lambda_hover, "- gives a string") != null);
    // Completing `obj.` while the lambda doesn't parse yet.
    const typing = "use lib, use types\nf: lib.function{ params: [types.struct{ name: types.string }], is: [obj] => obj. }\n";
    const typing_doc = try Document.init(testing.allocator, typing, options);
    defer typing_doc.deinit();
    try testing.expectEqualStrings("name keys values fields ", try labels(a, try typing_doc.completions(a, std.mem.indexOf(u8, typing, "obj. ").? + 4)));

    // `map` on a list: the types come from the items.
    const map_source = "use list: [{ n: 1 }]\nresult: list.map([x] => x.n * 2)\n";
    const map_doc = try Document.init(testing.allocator, map_source, options);
    defer map_doc.deinit();
    try testing.expect(std.mem.indexOf(u8, (try map_doc.hover(a, std.mem.indexOf(u8, map_source, "x]").?)).?, "x: an object { n }") != null);
    try testing.expect(std.mem.indexOf(u8, (try map_doc.hover(a, std.mem.indexOf(u8, map_source, "=>").?)).?, "- gives an integer") != null);
    // A lambda that is never called.
    const unused = "use f: [x] => x\n";
    const unused_doc = try Document.init(testing.allocator, unused, options);
    defer unused_doc.deinit();
    try testing.expect(std.mem.indexOf(u8, (try unused_doc.hover(a, std.mem.indexOf(u8, unused, "=>").?)).?, "Not called") != null);
}

test "opaque values in the editor" {
    var host = try @import("test_types.zig").Path.module(testing.allocator);
    defer host.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{ .libraries = &.{.{ .name = "host", .module = &host }} };
    const labels = struct {
        fn labels(alloc: Allocator, items: []const Completion) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (items) |item| try out.print(alloc, "{s} ", .{item.label});
            return out.items;
        }
    }.labels;

    const source = "use host\nuse p: host.Path.file(\"x/a\")\nuse u: host.later()\na: p.\n";
    const doc = try Document.init(testing.allocator, source, options);
    defer doc.deinit();
    // Methods, then the fields of the value view; also for unknown values.
    try testing.expectEqualStrings("join dir name keys values fields ", try labels(a, try doc.completions(a, std.mem.indexOf(u8, source, "p.\n").? + 2)));
    const unknown_source = "use host\nuse u: host.later()\na: u.\n";
    const unknown_doc = try Document.init(testing.allocator, unknown_source, options);
    defer unknown_doc.deinit();
    try testing.expectEqualStrings("join dir name keys values fields ", try labels(a, try unknown_doc.completions(a, unknown_source.len - 1)));
    // Inits where the type is expected.
    const arg_source = "use host\na: host.open()\n";
    const arg_doc = try Document.init(testing.allocator, arg_source, options);
    defer arg_doc.deinit();
    try testing.expect(std.mem.startsWith(u8, try labels(a, try arg_doc.completions(a, std.mem.indexOf(u8, arg_source, "(").? + 1)), ".file( "));
    const valid = "use host\nuse p: host.Path.file(\"x/a\")\nb: p.name\n";
    const valid_doc = try Document.init(testing.allocator, valid, options);
    defer valid_doc.deinit();
    const hover = (try valid_doc.hover(a, std.mem.indexOf(u8, valid, "p:").?)).?;
    try testing.expect(std.mem.indexOf(u8, hover, "use p: Path") != null);
    // Rest arguments of a union chosen by the value: the inits of its fields.
    const rest_source = "use host\nc: host.cat(\"a\", )\n";
    const rest_doc = try Document.init(testing.allocator, rest_source, options);
    defer rest_doc.deinit();
    try testing.expect(std.mem.indexOf(u8, try labels(a, try rest_doc.completions(a, std.mem.indexOf(u8, rest_source, ", ").? + 2)), ".file( ") != null);
    const cat_hover = (try rest_doc.hover(a, std.mem.indexOf(u8, rest_source, "cat").?)).?;
    try testing.expect(std.mem.indexOf(u8, cat_hover, "cat: fn((a string or Path)...) -> a string") != null);
}

test "definitions in library files" {
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const memory: analysis.MemoryFiles = .{ .entries = &.{
        .{ "./tools.sdn", "use lib, use types\n\n/// Greets.\ngreet: lib.function{ params: [types.string] }\nunits{ px: lib.unit{ dimension: \"length\" } }" },
    } };
    const source = "use std.library{ tools: .file(\"tools.sdn\") }\nuse tools\nx: tools.greet\ny: tools.units.px\n";
    const doc = try Document.init(testing.allocator, source, .{
        .libraries = &.{.{ .name = "std", .module = &std_lib }},
        .files = memory.files(),
    });
    defer doc.deinit();

    const greet = (try doc.definition(a, std.mem.indexOf(u8, source, "greet").?)).?.file;
    try testing.expectEqualStrings("./tools.sdn", greet.path);
    try testing.expectEqual(@as(u32, 3), greet.location.?.line);
    const px = (try doc.definition(a, std.mem.indexOf(u8, source, "px").?)).?.file;
    try testing.expectEqual(@as(u32, 4), px.location.?.line);
    try testing.expectEqual(@as(u32, 7), px.location.?.column);
    // The library itself: the file.
    const tools = (try doc.definition(a, std.mem.indexOf(u8, source, "use tools").? + 4)).?.file;
    try testing.expect(tools.location == null);
}

test "definitions of type members and schema fields" {
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const memory: analysis.MemoryFiles = .{ .entries = &.{
        .{ "./fs.sdn",
        \\use lib, use types
        \\Path: lib.opaque{
        \\  decls{ file: lib.function{ params: [types.string] } },
        \\  methods{ join: lib.function{ params: [types.string], returns: lib.self } },
        \\  value: types.struct{ dir: types.string, name: types.string },
        \\}
        },
        .{ "./app.schema.sdn",
        \\use types, use fs
        \\out: types.optional(fs.Path)
        \\window: types.struct{
        \\  width: types.int,
        \\} orelse { width: 1 }
        },
    } };
    const source =
        \\use std.library{ fs: .file("fs.sdn") }
        \\use std.schema(.file("app.schema.sdn"))
        \\out: .file("a/b")
        \\x: out.name
        \\y: out.join("c")
        \\window{ width: 2 }
        \\
    ;
    const doc = try Document.init(testing.allocator, source, .{
        .libraries = &.{.{ .name = "std", .module = &std_lib }},
        .files = memory.files(),
    });
    defer doc.deinit();
    const at = struct {
        fn at(text: []const u8, needle: []const u8) usize {
            return std.mem.indexOf(u8, text, needle).?;
        }
    }.at;

    // Inits, methods and value fields: where `lib.opaque` declares them.
    const init_def = (try doc.definition(a, at(source, "file(\"a/"))).?.file;
    try testing.expectEqualStrings("./fs.sdn", init_def.path);
    try testing.expectEqual(@as(u32, 2), init_def.location.?.line);
    try testing.expectEqual(@as(u32, 9), init_def.location.?.column);
    const name_def = (try doc.definition(a, at(source, "name\n"))).?.file;
    try testing.expectEqual(@as(u32, 4), name_def.location.?.line);
    const join_def = (try doc.definition(a, at(source, "join"))).?.file;
    try testing.expectEqual(@as(u32, 3), join_def.location.?.line);
    // Hover shows them too.
    try testing.expect(std.mem.startsWith(u8, (try doc.hover(a, at(source, "name\n"))).?, "```sdn\n(field) name: a string\n```"));
    try testing.expect(std.mem.startsWith(u8, (try doc.hover(a, at(source, "join"))).?, "```sdn\n(method) join(a string) -> Path\n```"));
    // Fields the schema declares, also nested ones.
    const out_def = (try doc.definition(a, at(source, "out:"))).?.file;
    try testing.expectEqualStrings("./app.schema.sdn", out_def.path);
    try testing.expectEqual(@as(u32, 1), out_def.location.?.line);
    const width_def = (try doc.definition(a, at(source, "width: 2"))).?.file;
    try testing.expectEqual(@as(u32, 3), width_def.location.?.line);

    // A type implemented in Zig: its place in the generated library.
    var host = try @import("test_types.zig").Path.module(testing.allocator);
    defer host.deinit(testing.allocator);
    const host_source = "use host\na: host.open(.file(\"x\"))\nuse p: host.Path.file(\"y/z\")\nb: p.name\nc: p.join(\"q\")\n";
    const host_doc = try Document.init(testing.allocator, host_source, .{ .libraries = &.{.{ .name = "host", .module = &host }} });
    defer host_doc.deinit();
    const generated = (try host_doc.definition(a, at(host_source, "file(\"x"))).?.generated;
    try testing.expectEqualStrings("host", generated.library);
    try testing.expectEqualStrings("Path.decls.file", generated.member);
    try testing.expectEqualStrings("Path.decls.file", (try host_doc.definition(a, at(host_source, "file(\"y"))).?.generated.member);
    try testing.expectEqualStrings("Path.value.name", (try host_doc.definition(a, at(host_source, "name"))).?.generated.member);
    try testing.expectEqualStrings("Path.methods.join", (try host_doc.definition(a, at(host_source, "join"))).?.generated.member);
    try testing.expect(std.mem.indexOf(u8, (try host_doc.hover(a, at(host_source, "file(\"y"))).?, "(init) file(a string) -> Path") != null);
    // The generated library knows those positions.
    const text = try @import("libgen.zig").generate(a, "host", &host);
    for ([_][]const u8{ "Path.decls.file", "Path.value.name", "Path.methods.join" }) |path| try testing.expect(text.find(path) != null);
}

test "completion after an init call while typing" {
    var host = try @import("test_types.zig").Path.module(testing.allocator);
    defer host.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const S: Type = .@"struct"("", &.{.{ .name = "out", .type = &@import("test_types.zig").Path.path_type }});
    // `out.` doesn't parse yet: the type comes from the schema and the init.
    const source = "use host\nout: .file(\"a/b\")\nx: out.\n";
    const doc = try Document.init(testing.allocator, source, .{ .libraries = &.{.{ .name = "host", .module = &host }}, .schema = &S });
    defer doc.deinit();
    var labels: std.ArrayList(u8) = .empty;
    for (try doc.completions(a, std.mem.indexOf(u8, source, "out.").? + 4)) |item| try labels.print(a, "{s} ", .{item.label});
    try testing.expectEqualStrings("join dir name keys values fields ", labels.items);
}

test "paths to names anywhere" {
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{ .libraries = &.{.{ .name = "std", .module = &std_lib }} };
    const find = struct {
        fn find(items: []const Completion, label: []const u8) ?Completion {
            for (items) |item| if (std.mem.eql(u8, item.label, label)) return item;
            return null;
        }
    }.find;

    const source =
        \\//! Doc.
        \\use std.library{}
        \\value{
        \\  max: 4,
        \\}
        \\data{
        \\  val: m
        \\}
        \\
    ;
    const doc = try Document.init(testing.allocator, source, options);
    defer doc.deinit();
    const cursor = std.mem.indexOf(u8, source, "val: m").? + "val: m".len;
    const items = try doc.completions(a, cursor);

    const value_max = find(items, "value.max").?;
    try testing.expectEqualStrings("max", value_max.filter_text.?);
    try testing.expectEqualStrings("value.max", value_max.insert_text.?);
    try testing.expect(value_max.import == null);
    try testing.expectEqualStrings("m", source[value_max.replace.?.start..value_max.replace.?.end]);

    // A library that isn't imported yet: `use std` goes before the directive.
    const std_max = find(items, "std.math.max").?;
    try testing.expectEqualStrings("std.math.max($0)", std_max.insert_text.?);
    try testing.expect(std_max.snippet);
    try testing.expectEqualStrings("use std\n", std_max.import.?.text);
    try testing.expectEqual(std.mem.indexOf(u8, source, "use std.library").?, std_max.import.?.offset);
    try testing.expect(find(items, "std.units.m") != null);

    // After an existing import, and no import once it is there.
    const imported_source = "use std\nuse x: 1\na: m\n";
    const imported = try Document.init(testing.allocator, imported_source, options);
    defer imported.deinit();
    const imported_items = try imported.completions(a, imported_source.len - 1);
    try testing.expect(find(imported_items, "std.math.max").?.import == null);

    // Through an alias.
    const alias_source = "use std\nuse math: std.math\na: ma\n";
    const alias = try Document.init(testing.allocator, alias_source, options);
    defer alias.deinit();
    const alias_max = find(try alias.completions(a, alias_source.len - 1), "math.max").?;
    try testing.expectEqualStrings("math.max($0)", alias_max.insert_text.?);
    try testing.expect(alias_max.import == null);

    const after_source = "//! Doc.\nuse lib0\na: m\n";
    const after = try Document.init(testing.allocator, after_source, options);
    defer after.deinit();
    const after_max = find(try after.completions(a, after_source.len - 1), "std.math.max").?;
    try testing.expectEqual(@as(usize, "//! Doc.\nuse lib0\n".len), after_max.import.?.offset);
}

test "hover on decl and enum literals" {
    var std_lib = try stdlib.createStdLibrary(testing.allocator);
    defer std_lib.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{ .libraries = &.{.{ .name = "std", .module = &std_lib }}, .builtins_by_use = true };

    const source = "use lib, use types\nm: types.enum(.a, .b)\n";
    const doc = try Document.init(testing.allocator, source, options);
    defer doc.deinit();

    const config_source = "use std.schema(.file(\"s.sdn\"))\n";
    const config = try Document.init(testing.allocator, config_source, options);
    defer config.deinit();
    const file = (try config.hover(a, std.mem.indexOf(u8, config_source, "file").?)).?;
    try testing.expect(std.mem.startsWith(u8, file, "```sdn\n.file(a string) -> DataSource\n```"));
}

test "init calls with rest arguments in the editor" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = try @import("test_types.zig").Path.module(testing.allocator);
    defer host.deinit(testing.allocator);
    // `.run(...)` takes strings or Paths after the first argument.
    const Run = struct {
        const params = [_]*const Type{&.string};
        fn later(_: *@import("Value.zig").Context, _: []const Value) @import("Value.zig").Error!Value {
            return .{ .unknown = &step };
        }
        const run_fn: @import("Value.zig").Function = .{ .call = later, .params = &params, .rest = &@import("test_types.zig").Path.arg_type, .returns = &step };
        const step: Type = .@"opaque"("Step", "", &.{.{ .name = "run", .value = .{ .function = &run_fn } }}, .{});
        const schema_type: Type = .@"struct"("", &.{.{ .name = "build", .type = &step }});
    };
    const options: Options = .{ .libraries = &.{.{ .name = "host", .module = &host }}, .schema = &Run.schema_type };
    const labels = struct {
        fn labels(alloc: Allocator, items: []const Completion) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (items) |item| try out.print(alloc, "{s} ", .{item.label});
            return out.items;
        }
    }.labels;

    const source = "build: .run(\"gcc\", )\n";
    const doc = try Document.init(testing.allocator, source, options);
    defer doc.deinit();
    try testing.expectEqualStrings(".file( ", try labels(a, try doc.completions(a, std.mem.indexOf(u8, source, ", ").? + 2)));
    // The call is closed, the cursor goes inside.
    const file_completion = (try doc.completions(a, std.mem.indexOf(u8, source, ", ").? + 2))[0];
    try testing.expectEqualStrings(".file($0)", file_completion.insert_text.?);
    try testing.expect(file_completion.snippet);
    const dotted = "build: .run(\"gcc\", .)\n";
    const dotted_doc = try Document.init(testing.allocator, dotted, options);
    defer dotted_doc.deinit();
    try testing.expectEqualStrings("file( ", try labels(a, try dotted_doc.completions(a, std.mem.indexOf(u8, dotted, ".)").? + 1)));

    const typed = "build: .run(\"gcc\", .file(\"x/a\"))\n";
    const typed_doc = try Document.init(testing.allocator, typed, options);
    defer typed_doc.deinit();
    const hover = (try typed_doc.hover(a, std.mem.indexOf(u8, typed, "file").?)).?;
    try testing.expectEqualStrings("```sdn\n.file(a string) -> Path\n```\n\nA file path.\n\nAn init of `host.Path` (one of a string or Path).", hover);

    // A failing init inside the arguments is marked where it is written.
    const broken = "build: .run(\"gcc\", .file())\n";
    const broken_doc = try Document.init(testing.allocator, broken, options);
    defer broken_doc.deinit();
    const diags = try broken_doc.diagnostics(a);
    try testing.expectEqual(@as(usize, 1), diags.len);
    try testing.expectEqualStrings("file", broken[diags[0].loc.start..diags[0].loc.end]);
    try testing.expectEqualStrings("expected 1 argument(s), found 0", diags[0].message);
}

test "documents being typed" {
    // Every prefix of the showcase is a document someone could be typing.
    const source = @embedFile("test.sdn");
    var lib = try stdlib.createStdLibrary(testing.allocator);
    defer lib.deinit(testing.allocator);
    const libs: []const Module.Named = &.{.{ .name = "std", .module = &lib }};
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
        _ = try t.doc.definition(a, i);
        _ = try t.doc.completions(a, i);
    }
}

test "completions of converted opaque types and union fields" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct {
        fn convert(_: *@import("Value.zig").Context, v: Value) @import("Value.zig").Error!Value {
            return v;
        }
        // Converts from `DataSource`: its `.file` can be used.
        const src: Type = .@"opaque"("Src", "", &.{}, .{ .coercions = &.{.from(&schema.data_source, convert)} });
        const backend: Type = .@"union"("", &.{ .{ .name = "none", .type = &.void }, .{ .name = "num", .type = &.int(.{}) } });
        const schema_type: Type = .@"struct"("", &.{ .{ .name = "src", .type = &src }, .{ .name = "b", .type = &backend } });
    };
    const options: Options = .{ .schema = &T.schema_type };
    const source = "src: \nb: \n";
    const doc = try Document.init(testing.allocator, source, options);
    defer doc.deinit();
    var labels: std.ArrayList(u8) = .empty;
    for (try doc.completions(a, std.mem.indexOf(u8, source, "\nb").?)) |item| try labels.print(a, "{s} ", .{item.label});
    try testing.expect(std.mem.indexOf(u8, labels.items, ".file(") != null);
    labels.clearRetainingCapacity();
    const items = try doc.completions(a, source.len - 1);
    for (items) |item| try labels.print(a, "{s} ", .{item.label});
    try testing.expect(std.mem.startsWith(u8, labels.items, ".none .num( "));
    try testing.expectEqualStrings(".num($0)", items[1].insert_text.?);
}
