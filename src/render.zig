//! The formatter. Writes a syntax tree back as canonical SDN.
//!
//! Style:
//! - 2 spaces of indentation.
//! - Root items one per line, without commas.
//! - An object, list or call whose last item has a trailing comma (or that
//!   contains comments, doc comments or multi-line parts) is written one
//!   item per line, each with a trailing comma. Otherwise it is collapsed
//!   onto one line: `{ a: 1, b: 2 }`, `[ 1, 2 ]`, `f(a, b)`.
//! - `name: { ... }` becomes `name{ ... }`.
//! - Switch prongs are always one per line.
//! - `//` comments between items and at the end of item lines are kept, as
//!   are single blank lines between items.
//!
//! Comments are not tokens; they are found in the source between tokens,
//! like zig fmt does. As a safety net, `format` re-parses its output and
//! checks that the tree is the same and that no comment was lost.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Ast = @import("Ast.zig");
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;

pub const Error = Allocator.Error || error{
    /// The tree has syntax errors.
    HasSyntaxErrors,
    /// A comment sits where the formatter can't keep it (e.g. inside an
    /// expression). `Report.line` says where.
    CommentLost,
    /// The output would mean something else. This is a formatter bug.
    ChangedMeaning,
};

pub const Report = struct {
    /// 1-based line of the problem, for `CommentLost`.
    line: u32 = 0,
};

/// Formats `tree`. The result is allocated with `gpa`.
pub fn format(gpa: Allocator, tree: *const Ast, report: *Report) Error![]u8 {
    if (tree.errors.len != 0) return error.HasSyntaxErrors;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var r: Renderer = .{ .tree = tree, .src = tree.source, .w = &out.writer, .arena = arena };
    r.renderDocument() catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    const text = try out.toOwnedSlice();
    errdefer gpa.free(text);

    try verify(arena, tree, text, report);
    return text;
}

/// Checks that `text` parses to the same tree as `tree` and has the same
/// comments.
fn verify(arena: Allocator, tree: *const Ast, text: []const u8, report: *Report) Error!void {
    const source = try arena.dupeSentinel(u8, text, 0);
    const formatted = try Ast.parse(arena, source);
    if (formatted.errors.len != 0) return error.ChangedMeaning;

    const before = try collectComments(arena, tree);
    const after = try collectComments(arena, &formatted);
    for (before, 0..) |comment, i| {
        if (i >= after.len or !std.mem.eql(u8, comment.text, after[i].text)) {
            report.line = comment.line;
            return error.CommentLost;
        }
    }
    if (after.len != before.len) return error.ChangedMeaning;

    var dump_before: Writer.Allocating = .init(arena);
    var dump_after: Writer.Allocating = .init(arena);
    tree.dump(&dump_before.writer) catch return error.OutOfMemory;
    formatted.dump(&dump_after.writer) catch return error.OutOfMemory;
    if (!std.mem.eql(u8, dump_before.written(), dump_after.written())) return error.ChangedMeaning;
}

const Comment = struct {
    text: []const u8,
    /// 1-based.
    line: u32,
};

/// All `//` comments (not doc comments) in source order.
fn collectComments(arena: Allocator, tree: *const Ast) Allocator.Error![]const Comment {
    var comments: std.ArrayList(Comment) = .empty;
    const starts = tree.tokens.items(.start);
    const ends = tree.tokens.items(.end);
    var pos: usize = 0;
    for (starts, ends) |start, end| {
        var i = pos;
        while (i + 1 < start) : (i += 1) {
            if (tree.source[i] == '/' and tree.source[i + 1] == '/') {
                const line_end = std.mem.indexOfScalarPos(u8, tree.source, i, '\n') orelse tree.source.len;
                const line: u32 = @intCast(std.mem.count(u8, tree.source[0..i], "\n") + 1);
                try comments.append(arena, .{ .text = std.mem.trimEnd(u8, tree.source[i..line_end], " \t\r"), .line = line });
                i = line_end;
            }
        }
        pos = end;
    }
    return comments.items;
}

const Renderer = struct {
    tree: *const Ast,
    src: [:0]const u8,
    w: *Writer,
    arena: Allocator,
    /// Whether something has been written on the current line.
    line_open: bool = false,

    const RenderError = Writer.Error || Allocator.Error;

    fn tag(r: *const Renderer, node: Node.Index) Node.Tag {
        return r.tree.nodes.items(.tag)[node];
    }

    fn mainToken(r: *const Renderer, node: Node.Index) TokenIndex {
        return r.tree.nodes.items(.main_token)[node];
    }

    fn data(r: *const Renderer, node: Node.Index) Node.Data {
        return r.tree.nodes.items(.data)[node];
    }

    fn tokenStart(r: *const Renderer, token: TokenIndex) usize {
        return r.tree.tokens.items(.start)[token];
    }

    fn tokenEnd(r: *const Renderer, token: TokenIndex) usize {
        return r.tree.tokens.items(.end)[token];
    }

    fn tokenTag(r: *const Renderer, token: TokenIndex) @import("Tokenizer.zig").Token.Tag {
        return r.tree.tokenTag(token);
    }

    fn write(r: *Renderer, bytes: []const u8) RenderError!void {
        try r.w.writeAll(bytes);
        r.line_open = true;
    }

    fn writeToken(r: *Renderer, t: TokenIndex) RenderError!void {
        try r.write(r.tree.tokenSlice(t));
    }

    fn endLine(r: *Renderer) RenderError!void {
        if (r.line_open) try r.w.writeByte('\n');
        r.line_open = false;
    }

    fn newLine(r: *Renderer, depth: usize) RenderError!void {
        try r.w.writeByte('\n');
        try r.w.splatByteAll(' ', depth * 2);
        r.line_open = false;
    }

    fn indent(r: *Renderer, depth: usize) RenderError!void {
        try r.w.splatByteAll(' ', depth * 2);
    }

    // -- Comments between items ---------------------------------------------

    const Gap = struct {
        /// A comment on the same line as what came before.
        trailing: ?[]const u8 = null,
        leading: []const LeadingComment = &.{},
        /// A blank line before what comes after the gap.
        blank_before_next: bool = false,
    };

    const LeadingComment = struct {
        text: []const u8,
        blank_before: bool,
    };

    /// Comments, commas and whitespace between two items.
    fn scanGap(r: *Renderer, start: usize, end: usize, allow_trailing: bool) Allocator.Error!Gap {
        var gap: Gap = .{};
        var leading: std.ArrayList(LeadingComment) = .empty;
        var newlines: usize = 0;
        var i = start;
        while (i < end) {
            const c = r.src[i];
            if (c == '\n') {
                newlines += 1;
                i += 1;
            } else if (c == '/' and i + 1 < end and r.src[i + 1] == '/') {
                const line_end = std.mem.indexOfScalarPos(u8, r.src, i, '\n') orelse r.src.len;
                const text = std.mem.trimEnd(u8, r.src[i..@min(line_end, end)], " \t\r");
                if (newlines == 0 and allow_trailing and gap.trailing == null and leading.items.len == 0) {
                    gap.trailing = text;
                } else {
                    try leading.append(r.arena, .{ .text = text, .blank_before = newlines >= 2 });
                }
                newlines = 0;
                i = @min(line_end, end);
            } else {
                // A comma counts as content for blank lines, so the comma
                // line after a multiline string doesn't look like one.
                if (c == ',') newlines = 0;
                i += 1;
            }
        }
        gap.leading = leading.items;
        gap.blank_before_next = newlines >= 2;
        return gap;
    }

    /// Whether there is a `//` comment between the tokens `first` and `last`.
    fn hasComment(r: *const Renderer, first: TokenIndex, last: TokenIndex) bool {
        var t = first;
        while (t < last) : (t += 1) {
            const between = r.src[r.tokenEnd(t)..r.tokenStart(t + 1)];
            if (std.mem.indexOf(u8, between, "//") != null) return true;
        }
        return false;
    }

    // -- Layout decisions -------------------------------------------------------

    /// Whether a node must be written over several lines.
    fn isMultiline(r: *const Renderer, node: Node.Index) bool {
        switch (r.tag(node)) {
            .multiline_string, .raw_string, .switch_expr => return true,
            .object, .list => {
                const close = r.tree.extraData(r.data(node).lhs, Node.Container).close;
                if (r.tokenTag(close - 1) == .comma) return true;
                if (r.hasComment(r.mainToken(node), close)) return true;
                for (r.tree.containerItems(node)) |item| {
                    if (r.tree.firstDocComment(item) != null or r.isMultiline(item)) return true;
                }
                return false;
            },
            .call => {
                const call = r.tree.extraData(r.data(node).rhs, Node.Call);
                if (r.tokenTag(call.r_paren - 1) == .comma) return true;
                if (r.hasComment(r.mainToken(node), call.r_paren)) return true;
            },
            else => {},
        }
        var it = r.tree.children(node);
        while (it.next()) |child| if (r.isMultiline(child)) return true;
        return false;
    }

    /// Whether a node ends with a multiline or raw string line, after which
    /// the next token must go on a new line.
    fn endsWithLine(r: *const Renderer, node: Node.Index) bool {
        return switch (r.tokenTag(r.tree.lastToken(node))) {
            .multiline_string_end, .raw_string_line => true,
            else => false,
        };
    }

    // -- Document ---------------------------------------------------------------

    fn renderDocument(r: *Renderer) RenderError!void {
        // `//!` doc comments.
        var t: TokenIndex = 0;
        var region_start: usize = 0;
        while (r.tokenTag(t) == .container_doc_comment) : (t += 1) {
            try r.writeToken(t);
            try r.endLine();
            region_start = r.tokenEnd(t);
        }
        const has_docs = t != 0;

        if (r.tag(0) == .root_list) {
            const list = r.data(0).lhs;
            const gap = try r.scanGap(region_start, r.tokenStart(r.mainToken(list)), false);
            try r.leadingComments(gap, 0, has_docs);
            if (has_docs and (gap.blank_before_next or gap.leading.len != 0)) {
                if (gap.leading.len == 0) try r.w.writeByte('\n');
            }
            try r.expr(list, 0);
            const rest = try r.scanGap(r.tokenEnd(r.tree.lastToken(list)), r.src.len, true);
            if (rest.trailing) |c| try r.write(try std.fmt.allocPrint(r.arena, " {s}", .{c}));
            try r.endLine();
            try r.leadingComments(rest, 0, true);
            return;
        }

        try r.sequence(.root, r.tree.rootItems(), region_start, r.src.len, 0, has_docs);
    }

    fn leadingComments(r: *Renderer, gap: Gap, depth: usize, blank_allowed: bool) RenderError!void {
        for (gap.leading, 0..) |comment, i| {
            if (comment.blank_before and (blank_allowed or i != 0)) try r.w.writeByte('\n');
            try r.indent(depth);
            try r.write(comment.text);
            try r.endLine();
        }
    }

    const SequenceKind = enum { root, object, list, args, prongs };

    /// Writes items one per line at `depth`, with the comments around them.
    /// Starts on the line of the opening token (or a fresh line for the
    /// root) and ends with a fresh line.
    fn sequence(
        r: *Renderer,
        kind: SequenceKind,
        items: []const Node.Index,
        region_start: usize,
        region_end: usize,
        depth: usize,
        blank_at_start: bool,
    ) RenderError!void {
        const commas = kind != .root;
        var pos = region_start;
        for (items, 0..) |item, i| {
            const first = if (r.tree.firstDocComment(item)) |doc| doc else r.tree.firstToken(item);
            const gap = try r.scanGap(pos, r.tokenStart(first), kind != .root or i != 0);
            if (gap.trailing) |c| try r.write(try std.fmt.allocPrint(r.arena, " {s}", .{c}));
            try r.endLine();
            const blank_allowed = i != 0 or blank_at_start;
            try r.leadingComments(gap, depth, blank_allowed);
            if (gap.blank_before_next and (blank_allowed or gap.leading.len != 0)) try r.w.writeByte('\n');

            // Doc comments.
            var doc = first;
            while (r.tokenTag(doc) == .doc_comment) : (doc += 1) {
                try r.indent(depth);
                try r.writeToken(doc);
                try r.endLine();
            }

            try r.indent(depth);
            switch (kind) {
                .root, .object => try r.objectItem(item, depth),
                .list, .args => {
                    if (r.tag(item) == .multiline_string or r.tag(item) == .raw_string) {
                        try r.stringLines(item, depth);
                    } else {
                        try r.expr(item, depth);
                    }
                },
                .prongs => try r.prong(item, depth),
            }
            if (commas) {
                if (r.endsWithLine(item)) try r.newLine(depth);
                try r.write(",");
            }
            pos = r.tokenEnd(r.tree.lastToken(item));
        }
        const gap = try r.scanGap(pos, region_end, items.len != 0 or kind != .root);
        if (gap.trailing) |c| try r.write(try std.fmt.allocPrint(r.arena, " {s}", .{c}));
        try r.endLine();
        try r.leadingComments(gap, depth, items.len != 0);
    }

    // -- Items ------------------------------------------------------------------

    /// A field or `use` in an object or the root.
    fn objectItem(r: *Renderer, item: Node.Index, depth: usize) RenderError!void {
        const main = r.mainToken(item);
        const value = r.data(item).lhs;
        if (r.tag(item) == .use_directive) {
            try r.write("use ");
            return r.expr(value, depth);
        }
        if (r.tag(item) == .use) {
            try r.write("use ");
            try r.writeToken(main + 1);
            if (value == 0) return;
        } else {
            try r.writeToken(main);
        }
        if (r.tag(value) == .object) return r.renderObject(value, depth);
        try r.write(":");
        try r.valueAfter(value, depth);
    }

    /// The value after `name:` or `=>`: on the same line after a space, or
    /// for multiline strings, on the following lines.
    fn valueAfter(r: *Renderer, value: Node.Index, depth: usize) RenderError!void {
        if (r.tag(value) == .multiline_string or r.tag(value) == .raw_string) {
            try r.newLine(depth + 1);
            return r.stringLines(value, depth + 1);
        }
        try r.write(" ");
        try r.expr(value, depth);
    }

    fn prong(r: *Renderer, node: Node.Index, depth: usize) RenderError!void {
        const d = r.data(node);
        const cases = r.tree.extraData(d.lhs, Node.SubRange);
        const case_nodes = r.tree.extraRange(cases.start, cases.end);
        if (case_nodes.len == 0) try r.write("else");
        for (case_nodes, 0..) |case, i| {
            if (i != 0) try r.write(", ");
            try r.expr(case, depth);
        }
        try r.write(" =>");
        try r.valueAfter(d.rhs, depth);
    }

    /// The lines of a multiline or raw string, the first at the current
    /// position, the others at `depth`.
    fn stringLines(r: *Renderer, node: Node.Index, depth: usize) RenderError!void {
        const d = r.data(node);
        if (r.tag(node) == .raw_string) {
            var t = d.lhs;
            while (t <= d.rhs) : (t += 1) {
                if (t != d.lhs) try r.newLine(depth);
                try r.writeToken(t);
            }
            return;
        }
        const lines = r.tree.extraData(d.lhs, Node.SubRange);
        for (r.tree.extraRange(lines.start, lines.end), 0..) |line, i| {
            if (i != 0) try r.newLine(depth);
            const close = r.tree.extraData(r.data(line).lhs, Node.Container).close;
            // Trailing spaces are part of the string.
            try r.write(r.src[r.tokenStart(r.mainToken(line))..r.tokenEnd(close)]);
        }
    }

    // -- Expressions --------------------------------------------------------------

    fn expr(r: *Renderer, node: Node.Index, depth: usize) RenderError!void {
        const main = r.mainToken(node);
        const d = r.data(node);
        switch (r.tag(node)) {
            .root, .root_list, .field, .use, .use_directive, .switch_prong, .multiline_string_line, .string_text, .string_ref => unreachable,
            .number_literal, .identifier, .bool_literal, .null_literal => try r.writeToken(main),
            .unit_literal => {
                try r.writeToken(main);
                try r.writeToken(main + 1);
            },
            .enum_literal => {
                try r.write(".");
                try r.writeToken(main + 1);
            },
            .string => {
                const close = r.tree.extraData(d.lhs, Node.Container).close;
                try r.write(r.src[r.tokenStart(main)..r.tokenEnd(close)]);
            },
            .multiline_string, .raw_string => {
                try r.newLine(depth + 1);
                try r.stringLines(node, depth + 1);
                try r.newLine(depth);
            },
            .object => try r.renderObject(node, depth),
            .list => try r.renderList(node, depth),
            .grouped_expression => {
                try r.write("(");
                try r.expr(d.lhs, depth);
                try r.write(")");
            },
            .bool_not => {
                try r.write("!");
                try r.expr(d.lhs, depth);
            },
            .negation => {
                try r.write("-");
                try r.expr(d.lhs, depth);
            },
            .binary => {
                try r.expr(d.lhs, depth);
                try r.write(" ");
                try r.writeToken(main);
                try r.write(" ");
                try r.expr(d.rhs, depth);
            },
            .field_access => {
                try r.expr(d.lhs, depth);
                try r.write(".");
                try r.writeToken(d.rhs);
            },
            .call => try r.renderCall(node, depth),
            .call_object => {
                try r.expr(d.lhs, depth);
                try r.renderObject(d.rhs, depth);
            },
            .index => {
                try r.expr(d.lhs, depth);
                try r.write("[");
                try r.expr(d.rhs, depth);
                try r.write("]");
            },
            .if_expr => {
                const branches = r.tree.extraData(d.rhs, Node.If);
                try r.write("if (");
                try r.expr(d.lhs, depth);
                try r.write(") ");
                try r.expr(branches.then_expr, depth);
                try r.write(" else ");
                try r.expr(branches.else_expr, depth);
            },
            .switch_expr => {
                const sw = r.tree.extraData(d.rhs, Node.Switch);
                try r.write("switch (");
                try r.expr(d.lhs, depth);
                try r.write(") {");
                const prongs = r.tree.extraRange(sw.prongs_start, sw.prongs_end);
                // The region starts after the `{` that follows `)`.
                const l_brace = r.tree.lastToken(d.lhs) + 2;
                try r.sequence(.prongs, prongs, r.tokenEnd(l_brace), r.tokenStart(sw.r_brace), depth + 1, false);
                try r.indent(depth);
                try r.write("}");
            },
            .use_expr => {
                try r.write("use ");
                try r.expr(d.lhs, depth);
            },
            .lambda, .lambda_variadic => {
                const lambda = r.tree.extraData(d.lhs, Node.Lambda);
                const params = r.tree.extraRange(lambda.params_start, lambda.params_end);
                if (r.tag(node) == .lambda_variadic) {
                    try r.writeToken(r.mainToken(params[0]));
                } else {
                    try r.write("[");
                    for (params, 0..) |param, i| {
                        if (i != 0) try r.write(", ");
                        try r.writeToken(r.mainToken(param));
                    }
                    try r.write("]");
                }
                try r.write(" => ");
                try r.expr(d.rhs, depth);
            },
            .lambda_param => unreachable,
        }
    }

    fn renderObject(r: *Renderer, node: Node.Index, depth: usize) RenderError!void {
        const close = r.tree.extraData(r.data(node).lhs, Node.Container).close;
        try r.container(.object, node, r.tree.containerItems(node), close, depth, "{", "}");
    }

    fn renderList(r: *Renderer, node: Node.Index, depth: usize) RenderError!void {
        const close = r.tree.extraData(r.data(node).lhs, Node.Container).close;
        try r.container(.list, node, r.tree.containerItems(node), close, depth, "[", "]");
    }

    fn renderCall(r: *Renderer, node: Node.Index, depth: usize) RenderError!void {
        const d = r.data(node);
        const info = r.tree.extraData(d.rhs, Node.Call);
        try r.expr(d.lhs, depth);
        const args = r.tree.extraRange(info.args_start, info.args_end);
        if (!r.isMultiline(node) or args.len == 0 and !r.hasComment(r.mainToken(node), info.r_paren)) {
            try r.write("(");
            for (args, 0..) |arg, i| {
                if (i != 0) try r.write(", ");
                try r.expr(arg, depth);
            }
            return r.write(")");
        }
        try r.write("(");
        try r.sequence(.args, args, r.tokenEnd(r.mainToken(node)), r.tokenStart(info.r_paren), depth + 1, false);
        try r.indent(depth);
        try r.write(")");
    }

    fn container(
        r: *Renderer,
        kind: SequenceKind,
        node: Node.Index,
        items: []const Node.Index,
        close: TokenIndex,
        depth: usize,
        open_text: []const u8,
        close_text: []const u8,
    ) RenderError!void {
        try r.write(open_text);
        const has_comment = r.hasComment(r.mainToken(node), close);
        if (items.len == 0 and !has_comment) return r.write(close_text);
        if (!r.isMultiline(node)) {
            try r.write(" ");
            for (items, 0..) |item, i| {
                if (i != 0) try r.write(", ");
                if (kind == .object) try r.objectItem(item, depth) else try r.expr(item, depth);
            }
            try r.write(" ");
            return r.write(close_text);
        }
        try r.sequence(kind, items, r.tokenEnd(r.mainToken(node)), r.tokenStart(close), depth + 1, false);
        try r.indent(depth);
        try r.write(close_text);
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testFormat(source: [:0]const u8, expected: []const u8) !void {
    var tree = try Ast.parse(testing.allocator, source);
    defer tree.deinit(testing.allocator);
    var report: Report = .{};
    const result = try format(testing.allocator, &tree, &report);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings(expected, result);

    // Formatting is idempotent.
    const again_source = try testing.allocator.dupeSentinel(u8, result, 0);
    defer testing.allocator.free(again_source);
    var again_tree = try Ast.parse(testing.allocator, again_source);
    defer again_tree.deinit(testing.allocator);
    const again = try format(testing.allocator, &again_tree, &report);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(result, again);
}

test "objects collapse without a trailing comma" {
    try testFormat("a:{b:1,c:2}", "a{ b: 1, c: 2 }\n");
    try testFormat("a{\n  b: 1\n  c: 2\n}", "a{ b: 1, c: 2 }\n");
    try testFormat("a{b:1,c:2,}", "a{\n  b: 1,\n  c: 2,\n}\n");
    try testFormat("a{\n\n}\nb: {}", "a{}\nb{}\n");
    try testFormat("a{ b{ c: 1 }, d: [1,2] }", "a{ b{ c: 1 }, d: [ 1, 2 ] }\n");
    try testFormat("a{ b{ c: 1, }, }", "a{\n  b{\n    c: 1,\n  },\n}\n");
}

test "root items" {
    try testFormat("a: 1, b: 2", "a: 1\nb: 2\n");
    try testFormat("use std\nuse m:std.math\nuse u{x:1}", "use std\nuse m: std.math\nuse u{ x: 1 }\n");
    try testFormat("use std.schema{file:\"s.sdn\"},a:1", "use std.schema{ file: \"s.sdn\" }\na: 1\n");
    // Single blank lines are kept, more are collapsed.
    try testFormat("a: 1\n\n\n\nb: 2\nc: 3", "a: 1\n\nb: 2\nc: 3\n");
    try testFormat("", "");
}

test "lists and calls" {
    try testFormat("a: [1,2,3]", "a: [ 1, 2, 3 ]\n");
    try testFormat("a: [\n1,\n2,\n]", "a: [\n  1,\n  2,\n]\n");
    try testFormat("a: []", "a: []\n");
    try testFormat("a: f( 1,2 )", "a: f(1, 2)\n");
    try testFormat("a: f(1,\n2,)", "a: f(\n  1,\n  2,\n)\n");
    try testFormat("a: std.screen{\n\n}", "a: std.screen{}\n");
    try testFormat("[1,{a:2},]", "[\n  1,\n  { a: 2 },\n]\n");
}

test "expressions" {
    try testFormat("a: 1+2*-x", "a: 1 + 2 * -x\n");
    try testFormat("a: !(x and y)orelse z", "a: !(x and y) orelse z\n");
    try testFormat("a: if(x)1 else 2", "a: if (x) 1 else 2\n");
    try testFormat("a: switch(x){.a,.b=>1,else=>2}", "a: switch (x) {\n  .a, .b => 1,\n  else => 2,\n}\n");
    try testFormat("a: .init( 1 )[0].x", "a: .init(1)[0].x\n");
    try testFormat("a: 12pt + use std.x", "a: 12pt + use std.x\n");
    try testFormat("@\"a b\": .@\"c d\"", "@\"a b\": .@\"c d\"\n");
}

test "lambdas" {
    try testFormat("a: [x,y]=>x+y", "a: [x, y] => x + y\n");
    try testFormat("a: args=>args", "a: args => args\n");
    try testFormat("a: xs.map( [x] => x*2 )", "a: xs.map([x] => x * 2)\n");
}

test "strings" {
    try testFormat("a: \"x $y \\$\"", "a: \"x $y \\$\"\n");
    try testFormat("a:\n\\\\one $x\n   \\\\two", "a:\n  \\\\one $x\n  \\\\two\n");
    try testFormat("o{ a:\n\\\\one\n,b: 1, }", "o{\n  a:\n    \\\\one\n  ,\n  b: 1,\n}\n");
    try testFormat("l: [\n#\\\\raw\n#\\\\two\n,]", "l: [\n  #\\\\raw\n  #\\\\two\n  ,\n]\n");
}

test "comments" {
    try testFormat(
        \\//! doc
        \\
        \\// leading
        \\a: 1 // trailing
        \\
        \\/// field doc
        \\b{
        \\  // inside
        \\  c: 1, // after c
        \\  // dangling
        \\}
    ,
        \\//! doc
        \\
        \\// leading
        \\a: 1 // trailing
        \\
        \\/// field doc
        \\b{
        \\  // inside
        \\  c: 1, // after c
        \\  // dangling
        \\}
        \\
    );
    try testFormat("a{ // after brace\n  b: 1,\n}", "a{ // after brace\n  b: 1,\n}\n");
    try testFormat("a: switch (x) {\n  // first\n  1 => 2,\n}", "a: switch (x) {\n  // first\n  1 => 2,\n}\n");
}

test "comments inside expressions are not lost" {
    var tree = try Ast.parse(testing.allocator, "a: 1 +\n  // here\n  2");
    defer tree.deinit(testing.allocator);
    var report: Report = .{};
    try testing.expectError(error.CommentLost, format(testing.allocator, &tree, &report));
    try testing.expectEqual(@as(u32, 2), report.line);
}

test "syntax errors are refused" {
    var tree = try Ast.parse(testing.allocator, "a: ");
    defer tree.deinit(testing.allocator);
    var report: Report = .{};
    try testing.expectError(error.HasSyntaxErrors, format(testing.allocator, &tree, &report));
}

test "showcase file formats and stays formatted" {
    var tree = try Ast.parse(testing.allocator, @embedFile("test.sdn"));
    defer tree.deinit(testing.allocator);
    var report: Report = .{};
    const result = try format(testing.allocator, &tree, &report);
    defer testing.allocator.free(result);
    const again_source = try testing.allocator.dupeSentinel(u8, result, 0);
    defer testing.allocator.free(again_source);
    var again_tree = try Ast.parse(testing.allocator, again_source);
    defer again_tree.deinit(testing.allocator);
    const again = try format(testing.allocator, &again_tree, &report);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(result, again);
}
