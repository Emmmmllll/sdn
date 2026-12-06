//! Error-tolerant recursive descent parser. Use it through `Ast.parse`.
//!
//! Errors are collected in `errors`. A function that can't continue returns
//! `error.ParseError`; the nearest object or list catches it, skips to the
//! next field or element and keeps going.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Token = @import("Tokenizer.zig").Token;

const Parse = @This();

pub const Error = error{ParseError} || Allocator.Error;

gpa: Allocator,
source: [:0]const u8,
token_tags: []const Token.Tag,
token_starts: []const Ast.ByteOffset,
token_ends: []const Ast.ByteOffset,
tok_i: TokenIndex = 0,
errors: std.ArrayList(Ast.Error) = .empty,
nodes: Ast.NodeList = .empty,
extra_data: std.ArrayList(u32) = .empty,
/// Temporary child lists. Each function shrinks it back before returning.
scratch: std.ArrayList(Node.Index) = .empty,
/// Set while parsing switch cases, where `x => ...` is a prong, not a lambda.
in_switch_case: bool = false,

pub fn deinit(p: *Parse) void {
    p.errors.deinit(p.gpa);
    p.nodes.deinit(p.gpa);
    p.extra_data.deinit(p.gpa);
    p.scratch.deinit(p.gpa);
}

// ---------------------------------------------------------------------------
// Helpers

fn current(p: *const Parse) Token.Tag {
    return p.token_tags[p.tok_i];
}

fn nextToken(p: *Parse) TokenIndex {
    const result = p.tok_i;
    p.tok_i += 1;
    return result;
}

fn eatToken(p: *Parse, tag: Token.Tag) ?TokenIndex {
    return if (p.current() == tag) p.nextToken() else null;
}

fn expectToken(p: *Parse, tag: Token.Tag) Error!TokenIndex {
    if (p.current() != tag) {
        try p.errors.append(p.gpa, .{ .tag = .expected_token, .token = p.tok_i, .expected_tag = tag });
        return error.ParseError;
    }
    return p.nextToken();
}

fn tokenSlice(p: *const Parse, token: TokenIndex) []const u8 {
    return p.source[p.token_starts[token]..p.token_ends[token]];
}

/// Whether a newline separates `token` from the token before it.
fn newlineBefore(p: *const Parse, token: TokenIndex) bool {
    if (token == 0) return true;
    const between = p.source[p.token_ends[token - 1]..p.token_starts[token]];
    return std.mem.indexOfScalar(u8, between, '\n') != null;
}

fn warnAt(p: *Parse, token: TokenIndex, tag: Ast.Error.Tag) Allocator.Error!void {
    try p.errors.append(p.gpa, .{ .tag = tag, .token = token });
}

fn warn(p: *Parse, tag: Ast.Error.Tag) Allocator.Error!void {
    try p.warnAt(p.tok_i, tag);
}

fn failAt(p: *Parse, token: TokenIndex, tag: Ast.Error.Tag) Error {
    try p.warnAt(token, tag);
    return error.ParseError;
}

fn fail(p: *Parse, tag: Ast.Error.Tag) Error {
    return p.failAt(p.tok_i, tag);
}

fn addNode(p: *Parse, tag: Node.Tag, main_token: TokenIndex, lhs: u32, rhs: u32) Allocator.Error!Node.Index {
    const index: Node.Index = @intCast(p.nodes.len);
    try p.nodes.append(p.gpa, .{ .tag = tag, .main_token = main_token, .data = .{ .lhs = lhs, .rhs = rhs } });
    return index;
}

fn addExtra(p: *Parse, extra: anytype) Allocator.Error!u32 {
    const info = @typeInfo(@TypeOf(extra)).@"struct";
    try p.extra_data.ensureUnusedCapacity(p.gpa, info.field_names.len);
    const result: u32 = @intCast(p.extra_data.items.len);
    inline for (info.field_names, info.field_types) |name, T| {
        comptime std.debug.assert(T == u32);
        p.extra_data.appendAssumeCapacity(@field(extra, name));
    }
    return result;
}

fn listToSpan(p: *Parse, list: []const Node.Index) Allocator.Error!Node.SubRange {
    try p.extra_data.appendSlice(p.gpa, list);
    const end: u32 = @intCast(p.extra_data.items.len);
    return .{ .start = end - @as(u32, @intCast(list.len)), .end = end };
}

// ---------------------------------------------------------------------------
// Document, objects, lists

pub fn parseRoot(p: *Parse) Allocator.Error!void {
    // Reserve node 0 for the root.
    _ = try p.addNode(.root, 0, 0, 0);
    while (p.current() == .container_doc_comment) p.tok_i += 1;

    if (p.current() == .l_bracket) {
        const list = p.parseList() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => 0,
        };
        if (list != 0 and p.current() != .eof) {
            try p.errors.append(p.gpa, .{ .tag = .expected_token, .token = p.tok_i, .expected_tag = .eof });
        }
        p.nodes.set(0, .{ .tag = .root_list, .main_token = 0, .data = .{ .lhs = list, .rhs = 0 } });
        return;
    }

    const items = try p.parseItems(.eof);
    p.nodes.set(0, .{ .tag = .root, .main_token = 0, .data = .{ .lhs = items.start, .rhs = items.end } });
}

/// Fields and `use` items up to `close` (not consumed).
fn parseItems(p: *Parse, close: Token.Tag) Allocator.Error!Node.SubRange {
    const top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(top);

    while (true) {
        const tag = p.current();
        if (tag == close or tag == .eof) break;
        if (tag == .container_doc_comment) {
            try p.warn(.misplaced_container_doc_comment);
            p.tok_i += 1;
            continue;
        }

        const item = p.parseItem() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => {
                p.recoverItem(close);
                continue;
            },
        };
        try p.scratch.append(p.gpa, item);

        // Items are separated by a comma or a newline.
        const next = p.current();
        if (next == .comma) {
            p.tok_i += 1;
        } else if (next != close and next != .eof and !p.newlineBefore(p.tok_i)) {
            switch (next) {
                // Looks like the next item: report the missing comma and go on.
                .identifier, .keyword_use, .doc_comment => try p.warn(.expected_comma_after_item),
                // Otherwise `parseItem` reports what's wrong.
                else => {},
            }
        }
    }
    return p.listToSpan(p.scratch.items[top..]);
}

/// Skips to the start of the next item after a parse error.
fn recoverItem(p: *Parse, close: Token.Tag) void {
    const start = p.tok_i;
    var depth: u32 = 0;
    while (true) {
        const tag = p.current();
        switch (tag) {
            .eof => return,
            .l_brace, .l_bracket, .l_paren => depth += 1,
            .r_brace, .r_bracket, .r_paren => {
                if (depth > 0) {
                    depth -= 1;
                } else if (tag == close) {
                    return;
                }
                // A stray closing token at depth 0 is skipped.
            },
            .comma => if (depth == 0) {
                p.tok_i += 1;
                return;
            },
            .identifier, .keyword_use, .doc_comment => {
                if (depth == 0 and p.tok_i != start and p.newlineBefore(p.tok_i)) return;
            },
            else => {},
        }
        p.tok_i += 1;
    }
}

fn parseItem(p: *Parse) Error!Node.Index {
    const doc_start = p.tok_i;
    while (p.current() == .doc_comment) p.tok_i += 1;
    switch (p.current()) {
        .identifier => return p.parseField(),
        .keyword_use => return p.parseUse(),
        else => {
            if (p.tok_i != doc_start) return p.failAt(doc_start, .unattached_doc_comment);
            return p.fail(.expected_item);
        },
    }
}

/// `name: value` or `name{ ... }`
fn parseField(p: *Parse) Error!Node.Index {
    const name = p.nextToken();
    const value = switch (p.current()) {
        .colon => blk: {
            p.tok_i += 1;
            break :blk try p.expectExpr();
        },
        .l_brace => try p.parseObject(),
        .l_bracket => return p.fail(.list_shorthand),
        else => return p.fail(.expected_colon_or_l_brace),
    };
    return p.addNode(.field, name, value, 0);
}

/// `use name`, `use name: value`, `use name{ ... }`, or a directive
/// `use a.b(...)` / `use a.b{ ... }` that binds no name.
fn parseUse(p: *Parse) Error!Node.Index {
    const use_token = p.nextToken();
    if (p.current() == .identifier and p.token_tags[p.tok_i + 1] == .period) {
        const expr = try p.expectExpr();
        return p.addNode(.use_directive, use_token, expr, 0);
    }
    _ = try p.expectToken(.identifier);
    const value: Node.Index = switch (p.current()) {
        .colon => blk: {
            p.tok_i += 1;
            break :blk try p.expectExpr();
        },
        .l_brace => try p.parseObject(),
        .l_bracket => return p.fail(.list_shorthand),
        else => 0,
    };
    return p.addNode(.use, use_token, value, 0);
}

fn parseObject(p: *Parse) Error!Node.Index {
    const l_brace = try p.expectToken(.l_brace);
    const items = try p.parseItems(.r_brace);
    const r_brace = try p.expectToken(.r_brace);
    return p.addNode(.object, l_brace, try p.addExtra(Node.Container{
        .start = items.start,
        .end = items.end,
        .close = r_brace,
    }), 0);
}

fn parseList(p: *Parse) Error!Node.Index {
    const l_bracket = try p.expectToken(.l_bracket);
    const top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(top);

    while (true) {
        // Doc comments may describe list elements too.
        while (p.current() == .doc_comment) p.tok_i += 1;
        if (p.current() == .r_bracket or p.current() == .eof) break;

        const element = p.expectExpr() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => {
                p.recoverListElement();
                continue;
            },
        };
        try p.scratch.append(p.gpa, element);

        switch (p.current()) {
            .comma => p.tok_i += 1,
            .r_bracket => break,
            // Report and continue as if the comma was there.
            else => try p.warn(.expected_comma_after_list_item),
        }
    }

    const elements = try p.listToSpan(p.scratch.items[top..]);
    const r_bracket = try p.expectToken(.r_bracket);
    return p.addNode(.list, l_bracket, try p.addExtra(Node.Container{
        .start = elements.start,
        .end = elements.end,
        .close = r_bracket,
    }), 0);
}

/// Skips past the next `,` (or up to `]`) after a parse error in a list.
fn recoverListElement(p: *Parse) void {
    var depth: u32 = 0;
    while (true) {
        switch (p.current()) {
            .eof => return,
            .l_brace, .l_bracket, .l_paren => depth += 1,
            .r_brace, .r_paren => depth -|= 1,
            .r_bracket => if (depth == 0) return else {
                depth -= 1;
            },
            .comma => if (depth == 0) {
                p.tok_i += 1;
                return;
            },
            else => {},
        }
        p.tok_i += 1;
    }
}

// ---------------------------------------------------------------------------
// Expressions

fn expectExpr(p: *Parse) Error!Node.Index {
    const node = try p.parseExpr();
    if (node == 0) return p.fail(.expected_expr);
    return node;
}

/// Returns 0 if no expression starts here.
fn parseExpr(p: *Parse) Error!Node.Index {
    return p.parseExprPrecedence(0);
}

const Assoc = enum { left, none };
const OperInfo = struct { prec: i8, assoc: Assoc = .left };

fn operInfo(tag: Token.Tag) ?OperInfo {
    return switch (tag) {
        .keyword_orelse => .{ .prec = 10 },
        .keyword_or => .{ .prec = 20 },
        .keyword_and => .{ .prec = 30 },
        .equal_equal,
        .bang_equal,
        .angle_bracket_left,
        .angle_bracket_left_equal,
        .angle_bracket_right,
        .angle_bracket_right_equal,
        => .{ .prec = 40, .assoc = .none },
        .plus, .minus => .{ .prec = 60 },
        .asterisk, .slash, .percent => .{ .prec = 70 },
        else => null,
    };
}

fn parseExprPrecedence(p: *Parse, min_prec: i32) Error!Node.Index {
    var node = try p.parsePrefixExpr();
    if (node == 0) return 0;

    var banned_prec: i8 = -1;
    while (true) {
        const info = operInfo(p.current()) orelse break;
        if (info.prec < min_prec) break;
        if (info.prec == banned_prec) return p.fail(.chained_comparison);

        const op = p.nextToken();
        const rhs = try p.parseExprPrecedence(info.prec + 1);
        if (rhs == 0) return p.fail(.expected_expr);
        node = try p.addNode(.binary, op, node, rhs);
        if (info.assoc == .none) banned_prec = info.prec;
    }
    return node;
}

fn parsePrefixExpr(p: *Parse) Error!Node.Index {
    const tag: Node.Tag = switch (p.current()) {
        .bang => .bool_not,
        .minus => .negation,
        else => return p.parsePostfixExpr(),
    };
    const op = p.nextToken();
    const operand = try p.parsePrefixExpr();
    if (operand == 0) return p.fail(.expected_expr);
    return p.addNode(tag, op, operand, 0);
}

fn parseFieldAccess(p: *Parse, target: Node.Index) Error!Node.Index {
    var node = target;
    if (node == 0) return 0;
    while (p.current() == .period) {
        const dot = p.nextToken();
        const name = try p.expectToken(.identifier);
        node = try p.addNode(.field_access, dot, node, name);
    }
    return node;
}

fn parsePostfixExpr(p: *Parse) Error!Node.Index {
    var node = try p.parsePrimaryExpr();
    if (node == 0) return 0;
    while (true) {
        switch (p.current()) {
            .period => node = try p.parseFieldAccess(node),
            .l_paren => node = try p.parseCall(node),
            .l_brace => {
                const object = try p.parseObject();
                node = try p.addNode(.call_object, p.nodes.items(.main_token)[object], node, object);
            },
            .l_bracket => {
                const l_bracket = p.nextToken();
                const index = try p.expectExpr();
                _ = try p.expectToken(.r_bracket);
                node = try p.addNode(.index, l_bracket, node, index);
            },
            else => return node,
        }
    }
}

fn parseCall(p: *Parse, callee: Node.Index) Error!Node.Index {
    const l_paren = p.nextToken();
    const top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(top);

    while (p.current() != .r_paren) {
        try p.scratch.append(p.gpa, try p.expectExpr());
        switch (p.current()) {
            .comma => p.tok_i += 1,
            .r_paren => break,
            else => return p.fail(.expected_comma_after_arg),
        }
    }
    const args = try p.listToSpan(p.scratch.items[top..]);
    const r_paren = try p.expectToken(.r_paren);
    return p.addNode(.call, l_paren, callee, try p.addExtra(Node.Call{
        .args_start = args.start,
        .args_end = args.end,
        .r_paren = r_paren,
    }));
}

fn parsePrimaryExpr(p: *Parse) Error!Node.Index {
    switch (p.current()) {
        .number_literal => return p.parseNumber(),
        .string_start => return p.parseString(),
        .multiline_string_start => return p.parseMultilineString(),
        .raw_string_line => return p.parseRawString(),
        .identifier => {
            // `args => ...`: a lambda taking all arguments as a list.
            if (!p.in_switch_case and p.token_tags[p.tok_i + 1] == .fat_arrow) return p.parseLambda();
            return p.addNode(.identifier, p.nextToken(), 0, 0);
        },
        .keyword_true, .keyword_false => return p.addNode(.bool_literal, p.nextToken(), 0, 0),
        .keyword_null => return p.addNode(.null_literal, p.nextToken(), 0, 0),
        .period => {
            const dot = p.nextToken();
            _ = try p.expectToken(.identifier);
            return p.addNode(.enum_literal, dot, 0, 0);
        },
        .l_paren => {
            const l_paren = p.nextToken();
            const expr = try p.expectExpr();
            const r_paren = try p.expectToken(.r_paren);
            return p.addNode(.grouped_expression, l_paren, expr, r_paren);
        },
        .l_brace => return p.parseObject(),
        .l_bracket => {
            // `[x, y] => ...`: a lambda, if `=>` follows the matching `]`.
            if (!p.in_switch_case and p.bracketIsLambda()) return p.parseLambda();
            return p.parseList();
        },
        .keyword_if => return p.parseIf(),
        .keyword_switch => return p.parseSwitch(),
        .keyword_use => return p.parseUseExpr(),
        else => return 0,
    }
}

fn parseNumber(p: *Parse) Error!Node.Index {
    const number = p.nextToken();
    if (!validNumber(p.tokenSlice(number))) try p.warnAt(number, .invalid_number);
    // A unit is an identifier written directly after the number.
    const has_unit = p.current() == .identifier and p.token_starts[p.tok_i] == p.token_ends[number];
    if (!has_unit) return p.addNode(.number_literal, number, 0, 0);

    const unit = p.nextToken();
    for (p.tokenSlice(unit)) |c| {
        if (!std.ascii.isAlphabetic(c)) {
            try p.warnAt(unit, .invalid_unit);
            break;
        }
    }
    return p.addNode(.unit_literal, number, 0, 0);
}

/// `if (cond) a else b`
fn parseIf(p: *Parse) Error!Node.Index {
    const if_token = p.nextToken();
    _ = try p.expectToken(.l_paren);
    const cond = try p.expectExpr();
    _ = try p.expectToken(.r_paren);
    const then_expr = try p.expectExpr();
    _ = try p.expectToken(.keyword_else);
    const else_expr = try p.expectExpr();
    return p.addNode(.if_expr, if_token, cond, try p.addExtra(Node.If{
        .then_expr = then_expr,
        .else_expr = else_expr,
    }));
}

/// `switch (subject) { a, b => x, else => y }`
fn parseSwitch(p: *Parse) Error!Node.Index {
    const switch_token = p.nextToken();
    _ = try p.expectToken(.l_paren);
    const subject = try p.expectExpr();
    _ = try p.expectToken(.r_paren);
    _ = try p.expectToken(.l_brace);

    const top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(top);
    while (p.current() != .r_brace) {
        try p.scratch.append(p.gpa, try p.parseSwitchProng());
        switch (p.current()) {
            .comma => p.tok_i += 1,
            .r_brace => break,
            else => return p.fail(.expected_comma_after_prong),
        }
    }
    const prongs = try p.listToSpan(p.scratch.items[top..]);
    const r_brace = try p.expectToken(.r_brace);
    return p.addNode(.switch_expr, switch_token, subject, try p.addExtra(Node.Switch{
        .prongs_start = prongs.start,
        .prongs_end = prongs.end,
        .r_brace = r_brace,
    }));
}

fn parseSwitchProng(p: *Parse) Error!Node.Index {
    const top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(top);

    if (p.eatToken(.keyword_else) == null) {
        const outer = p.in_switch_case;
        p.in_switch_case = true;
        defer p.in_switch_case = outer;
        while (true) {
            try p.scratch.append(p.gpa, try p.expectExpr());
            if (p.eatToken(.comma) == null or p.current() == .fat_arrow) break;
        }
    }
    const cases = try p.listToSpan(p.scratch.items[top..]);
    const arrow = try p.expectToken(.fat_arrow);
    const value = try p.expectExpr();
    return p.addNode(.switch_prong, arrow, try p.addExtra(cases), value);
}

/// Whether the `[` at the current token starts a lambda: its matching `]`
/// is followed by `=>`.
fn bracketIsLambda(p: *const Parse) bool {
    var depth: usize = 0;
    var i = p.tok_i;
    while (true) : (i += 1) {
        switch (p.token_tags[i]) {
            .eof => return false,
            .l_bracket, .l_brace, .l_paren => depth += 1,
            .r_bracket, .r_brace, .r_paren => {
                depth -= 1;
                if (depth == 0) return p.token_tags[i] == .r_bracket and p.token_tags[i + 1] == .fat_arrow;
            },
            else => {},
        }
    }
}

/// `[x, y] => body` or `args => body`.
fn parseLambda(p: *Parse) Error!Node.Index {
    const top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(top);
    const first = p.tok_i;
    const variadic = p.current() == .identifier;
    if (variadic) {
        try p.scratch.append(p.gpa, try p.addNode(.lambda_param, p.nextToken(), 0, 0));
    } else {
        _ = try p.expectToken(.l_bracket);
        while (p.current() != .r_bracket) {
            const index: u32 = @intCast(p.scratch.items.len - top);
            try p.scratch.append(p.gpa, try p.addNode(.lambda_param, try p.expectToken(.identifier), 0, index));
            if (p.eatToken(.comma) == null) break;
        }
        _ = try p.expectToken(.r_bracket);
    }
    const arrow = try p.expectToken(.fat_arrow);
    // Lambdas in the body are fine again, even inside a switch case.
    const outer = p.in_switch_case;
    p.in_switch_case = false;
    defer p.in_switch_case = outer;
    const body = try p.expectExpr();
    const params = try p.listToSpan(p.scratch.items[top..]);
    return p.addNode(if (variadic) .lambda_variadic else .lambda, arrow, try p.addExtra(Node.Lambda{
        .params_start = params.start,
        .params_end = params.end,
        .first_token = first,
    }), body);
}

/// `use a.b.c` as an expression.
fn parseUseExpr(p: *Parse) Error!Node.Index {
    const use_token = p.nextToken();
    var node = try p.addNode(.identifier, try p.expectToken(.identifier), 0, 0);
    while (p.current() == .period) {
        const dot = p.nextToken();
        const name = try p.expectToken(.identifier);
        node = try p.addNode(.field_access, dot, node, name);
    }
    return p.addNode(.use_expr, use_token, node, 0);
}

// ---------------------------------------------------------------------------
// Strings

fn parseString(p: *Parse) Error!Node.Index {
    const start = p.nextToken();
    return p.addNode(.string, start, try p.parseStringParts(false), 0);
}

fn parseMultilineString(p: *Parse) Error!Node.Index {
    const first = p.tok_i;
    const top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(top);

    while (p.current() == .multiline_string_start) {
        const line_start = p.nextToken();
        const parts = try p.parseStringParts(true);
        try p.scratch.append(p.gpa, try p.addNode(.multiline_string_line, line_start, parts, 0));
    }
    if (p.current() == .raw_string_line) {
        try p.warn(.mixed_multiline_string);
        while (p.current() == .raw_string_line) p.tok_i += 1;
    }

    const lines = try p.listToSpan(p.scratch.items[top..]);
    return p.addNode(.multiline_string, first, try p.addExtra(lines), 0);
}

fn parseRawString(p: *Parse) Error!Node.Index {
    const first = p.tok_i;
    while (p.current() == .raw_string_line) p.tok_i += 1;
    const last = p.tok_i - 1;
    if (p.current() == .multiline_string_start) {
        try p.warn(.mixed_multiline_string);
        // Skip the `\\` lines so they don't cause follow-up errors.
        while (p.current() == .multiline_string_start) {
            while (p.current() != .eof and p.current() != .multiline_string_end) p.tok_i += 1;
            _ = p.eatToken(.multiline_string_end);
        }
    }
    return p.addNode(.raw_string, first, first, last);
}

/// Parses string parts up to and including the closing `string_end`, or
/// `multiline_string_end` for a multiline line. Returns a `Container` index
/// in extra_data.
fn parseStringParts(p: *Parse, multiline: bool) Error!u32 {
    const top = p.scratch.items.len;
    defer p.scratch.shrinkRetainingCapacity(top);

    const end_tag: Token.Tag = if (multiline) .multiline_string_end else .string_end;
    while (true) {
        const tag = p.current();
        if (tag == end_tag) break;
        switch (tag) {
            .string_text => {
                try p.checkEscapes(p.tok_i);
                try p.scratch.append(p.gpa, try p.addNode(.string_text, p.nextToken(), 0, 0));
            },
            .string_ref => {
                const dollar = p.nextToken();
                // The tokenizer only emits path tokens directly after `$`,
                // and a `.` only when a name follows it.
                const name = p.eatToken(.identifier) orelse {
                    try p.warnAt(dollar, .unescaped_dollar);
                    continue;
                };
                var path = try p.addNode(.identifier, name, 0, 0);
                while (p.eatToken(.period)) |dot| {
                    path = try p.addNode(.field_access, dot, path, try p.expectToken(.identifier));
                }
                try p.scratch.append(p.gpa, try p.addNode(.string_ref, dollar, path, 0));
            },
            else => return p.fail(.unterminated_string),
        }
    }
    const parts = try p.listToSpan(p.scratch.items[top..]);
    return p.addExtra(Node.Container{ .start = parts.start, .end = parts.end, .close = p.nextToken() });
}

/// Reports the first invalid escape in a `string_text` token.
fn checkEscapes(p: *Parse, token: TokenIndex) Allocator.Error!void {
    const text = p.tokenSlice(token);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '\\') continue;
        i += 1;
        const len = escapeLength(text[i..]) orelse return p.warnAt(token, .invalid_escape);
        i += len - 1;
    }
}

/// Length of a valid escape body (the part after `\`), or null.
fn escapeLength(s: []const u8) ?usize {
    if (s.len == 0) return null;
    switch (s[0]) {
        '\\', '"', '$', 'n', 'r', 't' => return 1,
        'x' => {
            if (s.len < 3 or !std.ascii.isHex(s[1]) or !std.ascii.isHex(s[2])) return null;
            return 3;
        },
        'u' => {
            if (s.len < 2 or s[1] != '{') return null;
            var i: usize = 2;
            while (i < s.len and std.ascii.isHex(s[i])) i += 1;
            const digits = s[2..i];
            if (digits.len == 0 or digits.len > 6 or i >= s.len or s[i] != '}') return null;
            const value = std.fmt.parseInt(u32, digits, 16) catch return null;
            if (value > 0x10FFFF or (value >= 0xD800 and value <= 0xDFFF)) return null;
            return i + 1;
        },
        else => return null,
    }
}

fn validNumber(text: []const u8) bool {
    if (text.len > 2 and text[0] == '0') {
        const base: u8 = switch (text[1]) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => 0,
        };
        if (base != 0) return validDigits(text[2..], base);
    }
    if (text.len == 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'o' or text[1] == 'b')) return false;

    var mantissa = text;
    if (std.mem.indexOfAny(u8, text, "eE")) |e| {
        mantissa = text[0..e];
        var exponent = text[e + 1 ..];
        if (exponent.len > 0 and (exponent[0] == '+' or exponent[0] == '-')) exponent = exponent[1..];
        if (!validDigits(exponent, 10)) return false;
    }
    if (std.mem.indexOfScalar(u8, mantissa, '.')) |dot| {
        return validDigits(mantissa[0..dot], 10) and validDigits(mantissa[dot + 1 ..], 10);
    }
    return validDigits(mantissa, 10);
}

/// Digits in `base`, with single `_` only between digits.
fn validDigits(s: []const u8, base: u8) bool {
    if (s.len == 0 or s[0] == '_' or s[s.len - 1] == '_') return false;
    var prev_underscore = false;
    for (s) |c| {
        if (c == '_') {
            if (prev_underscore) return false;
            prev_underscore = true;
            continue;
        }
        prev_underscore = false;
        _ = std.fmt.charToDigit(c, base) catch return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testParse(source: [:0]const u8, expected: []const u8) !void {
    const gpa = testing.allocator;
    var tree = try Ast.parse(gpa, source);
    defer tree.deinit(gpa);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (tree.errors) |err| {
        try tree.renderError(err, &out.writer);
        try out.writer.writeByte('\n');
    }
    if (tree.errors.len != 0) {
        std.debug.print("unexpected errors:\n{s}", .{out.written()});
        return error.UnexpectedParseErrors;
    }
    try tree.dump(&out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

fn testErrors(source: [:0]const u8, expected: []const Ast.Error.Tag) !void {
    const gpa = testing.allocator;
    var tree = try Ast.parse(gpa, source);
    defer tree.deinit(gpa);

    const actual = try gpa.alloc(Ast.Error.Tag, tree.errors.len);
    defer gpa.free(actual);
    for (tree.errors, actual) |err, *tag| tag.* = err.tag;
    try testing.expectEqualSlices(Ast.Error.Tag, expected, actual);
}

test "fields and shorthand objects" {
    try testParse(
        \\//! doc
        \\a: 1
        \\b{ c: true, d: null }
        \\/// field doc
        \\e: [1, 2,]
    ,
        \\root
        \\  field a
        \\    number_literal 1
        \\  field b
        \\    object
        \\      field c
        \\        bool_literal true
        \\      field d
        \\        null_literal null
        \\  field e
        \\    list
        \\      number_literal 1
        \\      number_literal 2
        \\
    );
}

test "use forms" {
    try testParse(
        \\use std
        \\use math: std.math
        \\use util{ size: 69pt }
        \\x: use std.os
    ,
        \\root
        \\  use std
        \\  use math
        \\    field_access .math
        \\      identifier std
        \\  use util
        \\    object
        \\      field size
        \\        unit_literal 69pt
        \\  field x
        \\    use_expr
        \\      field_access .os
        \\        identifier std
        \\
    );
}

test "list document" {
    try testParse(
        \\//! a list
        \\[
        \\  { a: 1 },
        \\  [],
        \\]
    ,
        \\root_list
        \\  list
        \\    object
        \\      field a
        \\        number_literal 1
        \\    list
        \\
    );
}

test "operator precedence" {
    try testParse("a: x orelse 1 + 2 * -3 == 4 and !b",
        \\root
        \\  field a
        \\    binary orelse
        \\      identifier x
        \\      binary and
        \\        binary ==
        \\          binary +
        \\            number_literal 1
        \\            binary *
        \\              number_literal 2
        \\              negation
        \\                number_literal 3
        \\          number_literal 4
        \\        bool_not
        \\          identifier b
        \\
    );
}

test "postfix expressions" {
    try testParse("a: std.screen{ w: 1 }.size(2, .init())[0]",
        \\root
        \\  field a
        \\    index
        \\      call
        \\        field_access .size
        \\          call_object
        \\            field_access .screen
        \\              identifier std
        \\            object
        \\              field w
        \\                number_literal 1
        \\        number_literal 2
        \\        call
        \\          enum_literal .init
        \\      number_literal 0
        \\
    );
}

test "if and switch" {
    try testParse(
        \\a: if (x) 1 else 2
        \\b: switch (os.current) {
        \\  .linux, .windows => true,
        \\  else => false,
        \\}
    ,
        \\root
        \\  field a
        \\    if_expr
        \\      identifier x
        \\      number_literal 1
        \\      number_literal 2
        \\  field b
        \\    switch_expr
        \\      field_access .current
        \\        identifier os
        \\      switch_prong
        \\        enum_literal .linux
        \\        enum_literal .windows
        \\        =>
        \\          bool_literal true
        \\      switch_prong else
        \\        =>
        \\          bool_literal false
        \\
    );
}

test "strings" {
    try testParse(
        \\a: "x $a.b \$ \u{1F600} $c#.d."
        \\b:
        \\  \\line $c
        \\  \\
        \\  \\two
        \\c:
        \\  #\\raw $x
        \\  #\\raw 2
        \\d: ""
    ,
        \\root
        \\  field a
        \\    string
        \\      string_text "x "
        \\      string_ref
        \\        field_access .b
        \\          identifier a
        \\      string_text " \$ \u{1F600} "
        \\      string_ref
        \\        identifier c
        \\      string_text ".d."
        \\  field b
        \\    multiline_string
        \\      multiline_string_line
        \\        string_text "line "
        \\        string_ref
        \\          identifier c
        \\      multiline_string_line
        \\      multiline_string_line
        \\        string_text "two"
        \\  field c
        \\    raw_string
        \\      #\\raw $x
        \\      #\\raw 2
        \\  field d
        \\    string
        \\
    );
}

test "numbers and units" {
    // Only an identifier touching the number is a unit.
    try testParse(
        \\a: 1
        \\b: 2pt
        \\c: [3 , 4em]
    ,
        \\root
        \\  field a
        \\    number_literal 1
        \\  field b
        \\    unit_literal 2pt
        \\  field c
        \\    list
        \\      number_literal 3
        \\      unit_literal 4em
        \\
    );
    try testErrors("a: 1 pt", &.{ .expected_comma_after_item, .expected_colon_or_l_brace });
}

test "multiline string ends at the end of its line" {
    // A reference at the end of a line must not take tokens from the next line.
    try testParse(
        \\a:
        \\  \\x $c
        \\b: 1
    ,
        \\root
        \\  field a
        \\    multiline_string
        \\      multiline_string_line
        \\        string_text "x "
        \\        string_ref
        \\          identifier c
        \\  field b
        \\    number_literal 1
        \\
    );
    try testErrors("a:\n  \\\\x $\nb: 1", &.{.unescaped_dollar});
    // A raw string doesn't swallow the newline before the next field.
    try testErrors("a:\n  #\\\\x\nb: 1", &.{});
}

test "lambdas" {
    try testParse(
        \\a: [x, y] => x + y
        \\b: args => args
        \\c: [] => 1
        \\d: f([x] => x.name)
        \\e: switch (v) { x => [y] => y }
    ,
        \\root
        \\  field a
        \\    lambda x y
        \\      binary +
        \\        identifier x
        \\        identifier y
        \\  field b
        \\    lambda_variadic args
        \\      identifier args
        \\  field c
        \\    lambda
        \\      number_literal 1
        \\  field d
        \\    call
        \\      identifier f
        \\      lambda x
        \\        field_access .name
        \\          identifier x
        \\  field e
        \\    switch_expr
        \\      identifier v
        \\      switch_prong
        \\        identifier x
        \\        =>
        \\          lambda y
        \\            identifier y
        \\
    );
    // A list followed by something else stays a list.
    try testErrors("a: [x, y]", &.{});
    try testErrors("a: [1] => 2", &.{.expected_token});
}

test "literal errors" {
    try testErrors("a: 1__0", &.{.invalid_number});
    try testErrors("a: 0x", &.{.invalid_number});
    try testErrors("a: 1_", &.{.invalid_number});
    try testErrors("a: 0xfg", &.{.invalid_number});
    try testErrors("a: 5cm2", &.{.invalid_unit});
    try testErrors("a: \"\\q\"", &.{.invalid_escape});
    try testErrors("a: \"\\x0\"", &.{.invalid_escape});
    try testErrors("a: \"\\u{D800}\"", &.{.invalid_escape});
    try testErrors("a: \"5$\"", &.{.unescaped_dollar});
    try testErrors("a: \"$ x\"", &.{.unescaped_dollar});
    try testErrors("a: \"abc\nb: 1", &.{.unterminated_string});
    try testErrors("a: \"abc", &.{.unterminated_string});
    try testErrors("a:\n  \\\\x\n  #\\\\y\nb: 1", &.{.mixed_multiline_string});
    try testErrors("a:\n  #\\\\x\n  \\\\y $z\n  \\\\w\nb: 1", &.{.mixed_multiline_string});
}

test "syntax errors" {
    try testErrors("a: 1 b: 2", &.{.expected_comma_after_item});
    try testErrors("a: 1, b: 2", &.{});
    try testErrors("use std.schema{ file: \"s.sdn\" }, a: 1", &.{});
    try testErrors("a: [1 2]", &.{.expected_comma_after_list_item});
    try testErrors("a[1]", &.{.list_shorthand});
    try testErrors("a 1", &.{.expected_colon_or_l_brace});
    try testErrors("a: 1 == 2 == 3", &.{.chained_comparison});
    try testErrors("/// doc\n}", &.{.unattached_doc_comment});
    try testErrors("a: 1\n//! late", &.{.misplaced_container_doc_comment});
    try testErrors("[1] 2", &.{.expected_token});
    try testErrors("a: if (x) 1", &.{.expected_token});
    try testErrors("a: switch (x) { 1 => 2 3 => 4 }", &.{.expected_comma_after_prong});
    try testErrors("a: 1@", &.{.expected_item});
}

test "error recovery keeps later fields" {
    const gpa = testing.allocator;
    var tree = try Ast.parse(gpa,
        \\a: )
        \\b{ c: (1 + }
        \\d: 2
        \\e: [1, ), 3]
        \\f: 4
    );
    defer tree.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), tree.errors.len);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    for (tree.rootItems()) |item| {
        try names.append(gpa, tree.tokenSlice(tree.nodes.items(.main_token)[item]));
    }
    try testing.expectEqual(@as(usize, 4), names.items.len);
    try testing.expectEqualStrings("b", names.items[0]);
    try testing.expectEqualStrings("d", names.items[1]);
    try testing.expectEqualStrings("e", names.items[2]);
    try testing.expectEqualStrings("f", names.items[3]);
}

test "showcase file parses without errors" {
    const gpa = testing.allocator;
    var tree = try Ast.parse(gpa, @embedFile("test.sdn"));
    defer tree.deinit(gpa);
    for (tree.errors) |err| {
        const loc = tree.tokenLocation(err.token);
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try tree.renderError(err, &w);
        std.debug.print("test.sdn:{d}:{d}: {s}\n", .{ loc.line + 1, loc.column + 1, w.buffered() });
    }
    try testing.expectEqual(@as(usize, 0), tree.errors.len);
}

test "every prefix of the showcase file parses without crashing" {
    const gpa = testing.allocator;
    const source = @embedFile("test.sdn");
    for (0..source.len + 1) |len| {
        const prefix = try gpa.dupeSentinel(u8, source[0..len], 0);
        defer gpa.free(prefix);
        var tree = try Ast.parse(gpa, prefix);
        defer tree.deinit(gpa);
        // Every node's token range must be valid.
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @intCast(i);
            const first = tree.firstToken(node);
            const last = tree.lastToken(node);
            try testing.expect(first <= last);
            try testing.expect(last < tree.tokens.len);
        }
    }
}
