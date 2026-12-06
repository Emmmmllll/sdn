//! Syntax tree of an SDN document, modeled on `std.zig.Ast`.
//!
//! Nodes live in one flat list. Node 0 is always the root, so 0 also means
//! "no node" in optional slots. Child lists are stored in `extra_data`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Token = @import("Tokenizer.zig").Token;
const Tokenizer = @import("Tokenizer.zig");
const Parse = @import("Parse.zig");

source: [:0]const u8,
tokens: TokenList.Slice,
nodes: NodeList.Slice,
extra_data: []u32,
errors: []const Error,

const Ast = @This();

pub const TokenIndex = u32;
pub const ByteOffset = u32;

pub const TokenList = std.MultiArrayList(struct {
    tag: Token.Tag,
    start: ByteOffset,
    end: ByteOffset,
    /// 0-based line of the token start.
    line: u32,
});
pub const NodeList = std.MultiArrayList(Node);

/// Parses `source`. Syntax errors end up in `errors`; only allocation fails.
/// The tree references `source`, which must outlive it.
pub fn parse(gpa: Allocator, source: [:0]const u8) Allocator.Error!Ast {
    std.debug.assert(source.len <= std.math.maxInt(ByteOffset));

    var tokens: TokenList = .empty;
    defer tokens.deinit(gpa);
    // Rough guess to avoid most reallocations.
    try tokens.ensureTotalCapacity(gpa, source.len / 6 + 8);

    var tokenizer: Tokenizer = .init(source);
    while (true) {
        const token = tokenizer.next();
        // Tokens never span lines, so this is the line of the token.
        const line: u32 = tokenizer.line;
        try tokens.append(gpa, .{
            .tag = token.tag,
            .start = @intCast(token.loc.start),
            .end = @intCast(token.loc.end),
            .line = line,
        });
        if (token.tag == .eof) break;
    }

    var parser: Parse = .{
        .gpa = gpa,
        .source = source,
        .token_tags = tokens.items(.tag),
        .token_starts = tokens.items(.start),
        .token_ends = tokens.items(.end),
    };
    defer parser.deinit();
    try parser.parseRoot();

    const extra_data = try parser.extra_data.toOwnedSlice(gpa);
    errdefer gpa.free(extra_data);
    const errors = try parser.errors.toOwnedSlice(gpa);
    errdefer gpa.free(errors);

    return .{
        .source = source,
        .tokens = tokens.toOwnedSlice(),
        .nodes = parser.nodes.toOwnedSlice(),
        .extra_data = extra_data,
        .errors = errors,
    };
}

pub fn deinit(tree: *Ast, gpa: Allocator) void {
    tree.tokens.deinit(gpa);
    tree.nodes.deinit(gpa);
    gpa.free(tree.extra_data);
    gpa.free(tree.errors);
    tree.* = undefined;
}

pub const Node = struct {
    tag: Tag,
    main_token: TokenIndex,
    data: Data,

    pub const Index = u32;

    pub const Data = struct {
        lhs: u32,
        rhs: u32,
    };

    /// Range of node indices in `extra_data`.
    pub const SubRange = struct {
        start: u32,
        end: u32,
    };

    /// A child list plus the token that closes it.
    pub const Container = struct {
        start: u32,
        end: u32,
        close: TokenIndex,
    };

    pub const If = struct {
        then_expr: Index,
        else_expr: Index,
    };

    pub const Call = struct {
        args_start: u32,
        args_end: u32,
        r_paren: TokenIndex,
    };

    pub const Switch = struct {
        prongs_start: u32,
        prongs_end: u32,
        r_brace: TokenIndex,
    };

    pub const Lambda = struct {
        params_start: u32,
        params_end: u32,
        /// `[`, or the parameter of a variadic lambda.
        first_token: TokenIndex,
    };

    pub const Tag = enum {
        /// Object document. `lhs..rhs` is the range of items in extra_data.
        root,
        /// List document. `lhs` is the list node, or 0 if it failed to parse.
        root_list,
        /// `name: value` or `name{ ... }`. main_token is the name, `lhs` the value.
        field,
        /// `use name`, `use name: value`, `use name{ ... }`.
        /// main_token is `use`, the name is main_token + 1. `lhs` is the value or 0.
        use,
        /// `use a.b{ ... }`: a `use` that binds no name, evaluated for its
        /// effect (e.g. `use std.schema{ file: "..." }`). `lhs` is the expression.
        use_directive,
        /// `{ items }`. `lhs` is a `Container` in extra_data.
        object,
        /// `[ elements ]`. `lhs` is a `Container` in extra_data.
        list,

        /// main_token is the number.
        number_literal,
        /// `69pt`. main_token is the number, the unit is main_token + 1.
        unit_literal,
        /// `"..."`. main_token is `"`, `lhs` is a `Container` of string parts.
        string,
        /// Consecutive `\\` lines. `lhs` is a `SubRange` of `multiline_string_line`.
        multiline_string,
        /// One `\\` line. main_token is `\\`, `lhs` is a `Container` of string
        /// parts whose `close` is the line's `multiline_string_end` token.
        multiline_string_line,
        /// Consecutive `#\\` lines. `lhs` is the first, `rhs` the last line token.
        raw_string,
        /// Part of a string. main_token is the `string_text` token.
        string_text,
        /// `$a.b` inside a string. main_token is the `$` token, `lhs` the
        /// `identifier` or `field_access` node of the path.
        string_ref,

        /// main_token is the identifier.
        identifier,
        /// `.name`. main_token is `.`, the name is main_token + 1.
        enum_literal,
        /// `true` or `false`.
        bool_literal,
        null_literal,
        /// `( expr )`. `lhs` is the expression, `rhs` the `)` token.
        grouped_expression,
        /// `!lhs`
        bool_not,
        /// `-lhs`
        negation,
        /// `lhs op rhs`. main_token is the operator.
        binary,
        /// `lhs.name`. main_token is `.`, `rhs` is the name token.
        field_access,
        /// `lhs(args)`. main_token is `(`, `rhs` is a `Call` in extra_data.
        call,
        /// `lhs{ ... }`. main_token is `{`, `rhs` is the object node.
        call_object,
        /// `lhs[rhs]`. main_token is `[`.
        index,
        /// `if (lhs) then else else`. `rhs` is an `If` in extra_data.
        if_expr,
        /// `switch (lhs) { prongs }`. `rhs` is a `Switch` in extra_data.
        switch_expr,
        /// `cases => rhs`. main_token is `=>`. `lhs` is a `SubRange` of cases
        /// in extra_data; an empty range means `else`.
        switch_prong,
        /// `use path` as an expression. `lhs` is the path.
        use_expr,
        /// `[x, y] => rhs`. main_token is `=>`, `lhs` a `Lambda` in extra_data
        /// with the `lambda_param` nodes.
        lambda,
        /// `args => rhs`: all arguments as one list. Like `lambda`, with one param.
        lambda_variadic,
        /// A lambda parameter. main_token is its name, `rhs` its index.
        lambda_param,
    };
};

pub const Error = struct {
    tag: Tag,
    token: TokenIndex,
    /// Only for `expected_token`.
    expected_tag: Token.Tag = .invalid,

    pub const Tag = enum {
        expected_token,
        expected_expr,
        expected_item,
        expected_colon_or_l_brace,
        list_shorthand,
        expected_comma_after_item,
        expected_comma_after_list_item,
        expected_comma_after_arg,
        expected_comma_after_prong,
        unattached_doc_comment,
        misplaced_container_doc_comment,
        chained_comparison,
        unterminated_string,
        unescaped_dollar,
        invalid_escape,
        invalid_number,
        invalid_unit,
        mixed_multiline_string,
    };
};

// ---------------------------------------------------------------------------
// Accessors

pub fn tokenTag(tree: Ast, token: TokenIndex) Token.Tag {
    return tree.tokens.items(.tag)[token];
}

pub fn tokenSlice(tree: Ast, token: TokenIndex) []const u8 {
    return tree.source[tree.tokens.items(.start)[token]..tree.tokens.items(.end)[token]];
}

/// The name of an identifier token: `abc` for `abc`, `a b` for `@"a b"`.
pub fn identifierName(tree: Ast, token: TokenIndex) []const u8 {
    const slice = tree.tokenSlice(token);
    if (slice.len >= 3 and slice[0] == '@') return slice[2 .. slice.len - 1];
    return slice;
}

pub fn extraData(tree: Ast, index: usize, comptime T: type) T {
    var result: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names, 0..) |name, i| {
        @field(result, name) = tree.extra_data[index + i];
    }
    return result;
}

pub fn extraRange(tree: Ast, start: u32, end: u32) []const Node.Index {
    return tree.extra_data[start..end];
}

/// Children of an `object`, `list`, `string` or `multiline_string_line`.
pub fn containerItems(tree: Ast, node: Node.Index) []const Node.Index {
    const c = tree.extraData(tree.nodes.items(.data)[node].lhs, Node.Container);
    return tree.extraRange(c.start, c.end);
}

/// Items of the root object (empty for a list document).
pub fn rootItems(tree: Ast) []const Node.Index {
    const data = tree.nodes.items(.data)[0];
    if (tree.nodes.items(.tag)[0] != .root) return &.{};
    return tree.extraRange(data.lhs, data.rhs);
}

/// A step in a path to a value: a field name or a list index.
pub const PathSegment = union(enum) {
    field: []const u8,
    index: usize,
};

/// The token in the document that best matches `path`: the name of the
/// innermost field on the path that is written literally, or the first
/// token of a list element. Null if not even the first step is found.
pub fn locatePath(tree: *const Ast, path: []const PathSegment) ?TokenIndex {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    var found: ?TokenIndex = null;
    var node: Node.Index = if (tags[0] == .root_list) datas[0].lhs else 0;
    for (path) |segment| {
        if (node == 0 and tags[0] == .root_list) return found;
        switch (segment) {
            .field => |name| {
                const items = switch (tags[node]) {
                    .root => tree.rootItems(),
                    .object => tree.containerItems(node),
                    else => return found,
                };
                for (items) |item| {
                    if (tags[item] == .field and std.mem.eql(u8, tree.identifierName(main_tokens[item]), name)) {
                        found = main_tokens[item];
                        node = datas[item].lhs;
                        break;
                    }
                } else return found;
            },
            .index => |i| {
                if (tags[node] != .list) return found;
                const elements = tree.containerItems(node);
                if (i >= elements.len) return found;
                node = elements[i];
                found = tree.firstToken(node);
            },
        }
    }
    return found;
}

/// Writes a path like `a.b[2]`.
pub fn formatPath(path: []const PathSegment, w: *Writer) Writer.Error!void {
    for (path, 0..) |segment, i| switch (segment) {
        .field => |name| {
            if (i != 0) try w.writeByte('.');
            try w.writeAll(name);
        },
        .index => |index| try w.print("[{d}]", .{index}),
    };
}

/// The text of the `///` comments before a field or `use`, without the
/// slashes, one line each. Empty if there are none.
pub fn docText(tree: *const Ast, arena: Allocator, node: Node.Index) Allocator.Error![]const u8 {
    var token = tree.firstDocComment(node) orelse return "";
    var text: std.ArrayList(u8) = .empty;
    while (tree.tokenTag(token) == .doc_comment) : (token += 1) {
        if (text.items.len != 0) try text.append(arena, '\n');
        const line = tree.tokenSlice(token)["///".len..];
        try text.appendSlice(arena, if (line.len != 0 and line[0] == ' ') line[1..] else line);
    }
    return text.items;
}

/// The first of the `///` tokens directly before a field or `use`, if any.
/// The doc comments run from there up to `firstToken(node)`.
pub fn firstDocComment(tree: Ast, node: Node.Index) ?TokenIndex {
    var token = tree.firstToken(node);
    var result: ?TokenIndex = null;
    while (token > 0 and tree.tokenTag(token - 1) == .doc_comment) {
        token -= 1;
        result = token;
    }
    return result;
}

/// Iterates over the direct child nodes of a node.
pub const ChildIterator = struct {
    head: [3]Node.Index = undefined,
    head_len: u8 = 0,
    head_index: u8 = 0,
    tail: []const Node.Index = &.{},
    tail_index: usize = 0,

    pub fn next(it: *ChildIterator) ?Node.Index {
        if (it.head_index < it.head_len) {
            defer it.head_index += 1;
            return it.head[it.head_index];
        }
        if (it.tail_index < it.tail.len) {
            defer it.tail_index += 1;
            return it.tail[it.tail_index];
        }
        return null;
    }

    fn push(it: *ChildIterator, node: Node.Index) void {
        it.head[it.head_len] = node;
        it.head_len += 1;
    }
};

pub fn children(tree: Ast, node: Node.Index) ChildIterator {
    const data = tree.nodes.items(.data)[node];
    var it: ChildIterator = .{};
    switch (tree.nodes.items(.tag)[node]) {
        .root => it.tail = tree.extraRange(data.lhs, data.rhs),
        .root_list, .use => if (data.lhs != 0) it.push(data.lhs),
        .field, .string_ref, .grouped_expression, .bool_not, .negation, .use_expr, .field_access, .use_directive => it.push(data.lhs),
        .object, .list, .string, .multiline_string_line => it.tail = tree.containerItems(node),
        .multiline_string => {
            const lines = tree.extraData(data.lhs, Node.SubRange);
            it.tail = tree.extraRange(lines.start, lines.end);
        },
        .binary, .call_object, .index => {
            it.push(data.lhs);
            it.push(data.rhs);
        },
        .call => {
            const call = tree.extraData(data.rhs, Node.Call);
            it.push(data.lhs);
            it.tail = tree.extraRange(call.args_start, call.args_end);
        },
        .if_expr => {
            const if_data = tree.extraData(data.rhs, Node.If);
            it.push(data.lhs);
            it.push(if_data.then_expr);
            it.push(if_data.else_expr);
        },
        .switch_expr => {
            const sw = tree.extraData(data.rhs, Node.Switch);
            it.push(data.lhs);
            it.tail = tree.extraRange(sw.prongs_start, sw.prongs_end);
        },
        .switch_prong => {
            const cases = tree.extraData(data.lhs, Node.SubRange);
            it.tail = tree.extraRange(cases.start, cases.end);
            it.push(data.rhs);
        },
        .lambda, .lambda_variadic => {
            const lambda = tree.extraData(data.lhs, Node.Lambda);
            it.tail = tree.extraRange(lambda.params_start, lambda.params_end);
            it.push(data.rhs);
        },
        .lambda_param => {},
        .number_literal,
        .unit_literal,
        .raw_string,
        .string_text,
        .identifier,
        .enum_literal,
        .bool_literal,
        .null_literal,
        => {},
    }
    return it;
}

pub fn firstToken(tree: Ast, node: Node.Index) TokenIndex {
    const tags = tree.nodes.items(.tag);
    const main_tokens = tree.nodes.items(.main_token);
    const datas = tree.nodes.items(.data);
    var n = node;
    while (true) switch (tags[n]) {
        .binary, .field_access, .call, .call_object, .index => n = datas[n].lhs,
        .switch_prong => {
            const cases = tree.extraData(datas[n].lhs, Node.SubRange);
            if (cases.start == cases.end) return main_tokens[n] - 1;
            n = tree.extra_data[cases.start];
        },
        .root, .root_list => return 0,
        .lambda, .lambda_variadic => return tree.extraData(datas[n].lhs, Node.Lambda).first_token,
        else => return main_tokens[n],
    };
}

pub fn lastToken(tree: Ast, node: Node.Index) TokenIndex {
    const tags = tree.nodes.items(.tag);
    const main_tokens = tree.nodes.items(.main_token);
    const datas = tree.nodes.items(.data);
    var n = node;
    while (true) switch (tags[n]) {
        .root => {
            // The token before EOF, or 0 for an empty document.
            const len: TokenIndex = @intCast(tree.tokens.len);
            return if (len >= 2) len - 2 else 0;
        },
        .root_list => {
            if (datas[n].lhs == 0) return 0;
            n = datas[n].lhs;
        },
        .field => n = datas[n].lhs,
        .use => {
            if (datas[n].lhs == 0) return main_tokens[n] + 1;
            n = datas[n].lhs;
        },
        .object, .list, .string, .multiline_string_line => {
            return tree.extraData(datas[n].lhs, Node.Container).close;
        },
        .multiline_string => {
            const lines = tree.extraData(datas[n].lhs, Node.SubRange);
            n = tree.extra_data[lines.end - 1];
        },
        .raw_string, .grouped_expression, .field_access => return datas[n].rhs,
        .number_literal, .string_text, .identifier, .bool_literal, .null_literal, .lambda_param => return main_tokens[n],
        .lambda, .lambda_variadic => n = datas[n].rhs,
        .unit_literal, .enum_literal => return main_tokens[n] + 1,
        .bool_not, .negation, .use_expr, .string_ref, .use_directive => n = datas[n].lhs,
        .binary, .call_object, .switch_prong => n = datas[n].rhs,
        .index => return tree.lastToken(datas[n].rhs) + 1,
        .call => return tree.extraData(datas[n].rhs, Node.Call).r_paren,
        .if_expr => n = tree.extraData(datas[n].rhs, Node.If).else_expr,
        .switch_expr => return tree.extraData(datas[n].rhs, Node.Switch).r_brace,
    };
}

// ---------------------------------------------------------------------------
// Locations and errors

pub const Location = struct {
    /// 0-based.
    line: u32,
    /// 0-based, in bytes.
    column: u32,
    line_start: u32,
    line_end: u32,
};

pub fn tokenLocation(tree: Ast, token: TokenIndex) Location {
    const offset = tree.tokens.items(.start)[token];
    var loc: Location = .{ .line = 0, .column = 0, .line_start = 0, .line_end = 0 };
    for (tree.source[0..offset], 0..) |c, i| {
        if (c == '\n') {
            loc.line += 1;
            loc.line_start = @intCast(i + 1);
        }
    }
    loc.column = offset - loc.line_start;
    loc.line_end = @intCast(std.mem.indexOfScalarPos(u8, tree.source, offset, '\n') orelse tree.source.len);
    return loc;
}

fn writeTagName(w: *Writer, tag: Token.Tag) Writer.Error!void {
    if (tag.lexeme()) |lexeme| return w.print("'{s}'", .{lexeme});
    return w.writeAll(switch (tag) {
        .eof => "end of file",
        else => tag.symbol(),
    });
}

fn writeFound(tree: Ast, w: *Writer, token: TokenIndex) Writer.Error!void {
    const slice = tree.tokenSlice(token);
    switch (tree.tokenTag(token)) {
        .eof => try w.writeAll("end of file"),
        else => if (slice.len == 0) try w.writeAll("end of line") else try w.print("'{s}'", .{slice}),
    }
}

pub fn renderError(tree: Ast, err: Error, w: *Writer) Writer.Error!void {
    switch (err.tag) {
        .expected_token => {
            try w.writeAll("expected ");
            try writeTagName(w, err.expected_tag);
            try w.writeAll(", found ");
            try tree.writeFound(w, err.token);
        },
        .expected_expr => {
            try w.writeAll("expected expression, found ");
            try tree.writeFound(w, err.token);
        },
        .expected_item => {
            try w.writeAll("expected field or 'use', found ");
            try tree.writeFound(w, err.token);
        },
        .expected_colon_or_l_brace => {
            try w.writeAll("expected ':' or '{' after field name, found ");
            try tree.writeFound(w, err.token);
        },
        .list_shorthand => try w.writeAll("lists have no shorthand, write 'name: [ ... ]'"),
        .expected_comma_after_item => try w.writeAll("fields on the same line must be separated by ','"),
        .expected_comma_after_list_item => {
            try w.writeAll("expected ',' or ']' after list item, found ");
            try tree.writeFound(w, err.token);
        },
        .expected_comma_after_arg => {
            try w.writeAll("expected ',' or ')' after argument, found ");
            try tree.writeFound(w, err.token);
        },
        .expected_comma_after_prong => {
            try w.writeAll("expected ',' or '}' after switch prong, found ");
            try tree.writeFound(w, err.token);
        },
        .unattached_doc_comment => try w.writeAll("doc comment is not attached to a field"),
        .misplaced_container_doc_comment => try w.writeAll("'//!' doc comments are only allowed at the start of the document"),
        .chained_comparison => try w.writeAll("comparison operators cannot be chained"),
        .unterminated_string => try w.writeAll("unterminated string"),
        .unescaped_dollar => try w.writeAll("'$' must be followed by a name, write '\\$' for a literal '$'"),
        .invalid_escape => try w.writeAll("invalid escape sequence"),
        .invalid_number => try w.writeAll("invalid number literal"),
        .invalid_unit => try w.writeAll("units may only contain letters"),
        .mixed_multiline_string => try w.writeAll("'\\\\' and '#\\\\' lines cannot be mixed in one string"),
    }
}

// ---------------------------------------------------------------------------
// Debug output

/// Writes the tree as an indented outline. Used by `sdn ast` and the tests.
pub fn dump(tree: Ast, w: *Writer) Writer.Error!void {
    try tree.dumpNode(w, 0, 0);
}

fn dumpNode(tree: Ast, w: *Writer, node: Node.Index, depth: usize) Writer.Error!void {
    const tag = tree.nodes.items(.tag)[node];
    const main = tree.nodes.items(.main_token)[node];
    const data = tree.nodes.items(.data)[node];

    try w.splatByteAll(' ', depth * 2);
    try w.writeAll(@tagName(tag));
    switch (tag) {
        .field, .identifier, .number_literal, .bool_literal, .null_literal => {
            try w.print(" {s}", .{tree.tokenSlice(main)});
        },
        .use => try w.print(" {s}", .{tree.tokenSlice(main + 1)}),
        .unit_literal => try w.print(" {s}{s}", .{ tree.tokenSlice(main), tree.tokenSlice(main + 1) }),
        .enum_literal => try w.print(" .{s}", .{tree.tokenSlice(main + 1)}),
        .string_text => try w.print(" \"{s}\"", .{tree.tokenSlice(main)}),
        .binary => try w.print(" {s}", .{tree.tokenSlice(main)}),
        .field_access => try w.print(" .{s}", .{tree.tokenSlice(data.rhs)}),
        .switch_prong => if (tree.extraData(data.lhs, Node.SubRange).start == tree.extraData(data.lhs, Node.SubRange).end) {
            try w.writeAll(" else");
        },
        .lambda, .lambda_variadic => {
            const lambda = tree.extraData(data.lhs, Node.Lambda);
            for (tree.extraRange(lambda.params_start, lambda.params_end)) |param| try w.print(" {s}", .{tree.tokenSlice(tree.nodes.items(.main_token)[param])});
        },
        else => {},
    }
    try w.writeByte('\n');

    const d = depth + 1;
    switch (tag) {
        .root => for (tree.extraRange(data.lhs, data.rhs)) |child| try tree.dumpNode(w, child, d),
        .root_list => if (data.lhs != 0) try tree.dumpNode(w, data.lhs, d),
        .field, .grouped_expression, .bool_not, .negation, .use_expr, .field_access, .string_ref, .use_directive => {
            try tree.dumpNode(w, data.lhs, d);
        },
        .use => if (data.lhs != 0) try tree.dumpNode(w, data.lhs, d),
        .object, .list, .string, .multiline_string_line => {
            for (tree.containerItems(node)) |child| try tree.dumpNode(w, child, d);
        },
        .multiline_string => {
            const lines = tree.extraData(data.lhs, Node.SubRange);
            for (tree.extraRange(lines.start, lines.end)) |child| try tree.dumpNode(w, child, d);
        },
        .raw_string => {
            var token = data.lhs;
            while (token <= data.rhs) : (token += 1) {
                try w.splatByteAll(' ', d * 2);
                try w.print("{s}\n", .{tree.tokenSlice(token)});
            }
        },
        .binary, .call_object, .index => {
            try tree.dumpNode(w, data.lhs, d);
            try tree.dumpNode(w, data.rhs, d);
        },
        .call => {
            const call = tree.extraData(data.rhs, Node.Call);
            try tree.dumpNode(w, data.lhs, d);
            for (tree.extraRange(call.args_start, call.args_end)) |arg| try tree.dumpNode(w, arg, d);
        },
        .if_expr => {
            const if_data = tree.extraData(data.rhs, Node.If);
            try tree.dumpNode(w, data.lhs, d);
            try tree.dumpNode(w, if_data.then_expr, d);
            try tree.dumpNode(w, if_data.else_expr, d);
        },
        .switch_expr => {
            const sw = tree.extraData(data.rhs, Node.Switch);
            try tree.dumpNode(w, data.lhs, d);
            for (tree.extraRange(sw.prongs_start, sw.prongs_end)) |prong| try tree.dumpNode(w, prong, d);
        },
        .switch_prong => {
            const cases = tree.extraData(data.lhs, Node.SubRange);
            for (tree.extraRange(cases.start, cases.end)) |case| try tree.dumpNode(w, case, d);
            try w.splatByteAll(' ', d * 2);
            try w.writeAll("=>\n");
            try tree.dumpNode(w, data.rhs, d + 1);
        },
        .lambda, .lambda_variadic => try tree.dumpNode(w, data.rhs, d),
        .number_literal,
        .unit_literal,
        .string_text,
        .identifier,
        .enum_literal,
        .bool_literal,
        .null_literal,
        .lambda_param,
        => {},
    }
}

test {
    _ = Parse;
}
