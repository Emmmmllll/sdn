//! Turns SDN source into tokens. Does not allocate.
//!
//! Plain comments and whitespace are skipped. Strings are split into parts so
//! that interpolated references keep their own source ranges:
//!
//!     "a $b.c!"
//!     string_start string_text string_ref identifier period identifier
//!     string_text string_end
//!
//! Each line of a multiline string is lexed the same way, between
//! `multiline_string_start` (`\\`) and a zero-length `multiline_string_end`
//! at the end of the line.
//! Raw string lines (`#\\ ...`) are a single token each.

const std = @import("std");

pub const Token = struct {
    tag: Tag,
    loc: Loc,

    pub const Loc = struct {
        start: usize,
        end: usize,
    };

    pub const keywords = std.StaticStringMap(Tag).initComptime(.{
        .{ "use", .keyword_use },
        .{ "if", .keyword_if },
        .{ "else", .keyword_else },
        .{ "switch", .keyword_switch },
        .{ "and", .keyword_and },
        .{ "or", .keyword_or },
        .{ "orelse", .keyword_orelse },
        .{ "true", .keyword_true },
        .{ "false", .keyword_false },
        .{ "null", .keyword_null },
    });

    pub fn getKeyword(bytes: []const u8) ?Tag {
        return keywords.get(bytes);
    }

    pub const Tag = enum {
        invalid,
        eof,

        /// `name` or `@"any name"`. See `Ast.identifierName`.
        identifier,
        number_literal,

        /// `"`
        string_start,
        /// Raw text between string parts, escapes not yet decoded.
        string_text,
        /// `$` starting a reference. The path follows as `identifier`
        /// and `period` tokens.
        string_ref,
        /// end of a string '"'
        string_end,
        /// `\\` starting one line of a multiline string.
        multiline_string_start,
        /// Zero-length token at the end of a multiline string line.
        multiline_string_end,
        /// `#\\ ...` up to (not including) the newline. No escapes, no interpolation.
        raw_string_line,

        /// `//! ...` up to (not including) the newline.
        container_doc_comment,
        /// `/// ...` up to (not including) the newline.
        doc_comment,

        l_brace,
        r_brace,
        l_bracket,
        r_bracket,
        l_paren,
        r_paren,
        comma,
        colon,
        period,
        fat_arrow,

        plus,
        minus,
        asterisk,
        slash,
        percent,
        bang,
        equal_equal,
        bang_equal,
        angle_bracket_left,
        angle_bracket_left_equal,
        angle_bracket_right,
        angle_bracket_right_equal,

        keyword_use,
        keyword_if,
        keyword_else,
        keyword_switch,
        keyword_and,
        keyword_or,
        keyword_orelse,
        keyword_true,
        keyword_false,
        keyword_null,

        /// Fixed source text of the token, or null if it varies.
        pub fn lexeme(tag: Tag) ?[]const u8 {
            return switch (tag) {
                .invalid,
                .eof,
                .identifier,
                .number_literal,
                .string_text,
                .string_ref,
                .multiline_string_end,
                .raw_string_line,
                .container_doc_comment,
                .doc_comment,
                => null,

                .string_start, .string_end => "\"",
                .multiline_string_start => "\\\\",
                .l_brace => "{",
                .r_brace => "}",
                .l_bracket => "[",
                .r_bracket => "]",
                .l_paren => "(",
                .r_paren => ")",
                .comma => ",",
                .colon => ":",
                .period => ".",
                .fat_arrow => "=>",
                .plus => "+",
                .minus => "-",
                .asterisk => "*",
                .slash => "/",
                .percent => "%",
                .bang => "!",
                .equal_equal => "==",
                .bang_equal => "!=",
                .angle_bracket_left => "<",
                .angle_bracket_left_equal => "<=",
                .angle_bracket_right => ">",
                .angle_bracket_right_equal => ">=",
                .keyword_use => "use",
                .keyword_if => "if",
                .keyword_else => "else",
                .keyword_switch => "switch",
                .keyword_and => "and",
                .keyword_or => "or",
                .keyword_orelse => "orelse",
                .keyword_true => "true",
                .keyword_false => "false",
                .keyword_null => "null",
            };
        }

        pub fn symbol(tag: Tag) []const u8 {
            return tag.lexeme() orelse switch (tag) {
                .invalid => "invalid token",
                .eof => "EOF",
                .identifier => "an identifier",
                .number_literal => "a number literal",
                .string_text => "string text",
                .string_ref => "a string reference",
                .multiline_string_end => "end of line",
                .raw_string_line => "a raw string",
                .container_doc_comment, .doc_comment => "a doc comment",
                else => unreachable,
            };
        }
    };
};

const State = enum {
    code,
    string,
    string_ref,
    string_end,
    multiline_string,
    multiline_string_ref,
};

buffer: []const u8,
index: usize = 0,
line: u32 = 0,
state: State = .code,

const Tokenizer = @This();

pub fn init(buffer: []const u8) Tokenizer {
    var tokenizer = Tokenizer{
        .buffer = buffer,
    };
    // Skip the UTF-8 BOM if present.
    const utf8_bom = "\xEF\xBB\xBF";
    if (tokenizer.peekMatch(utf8_bom, 0)) tokenizer.advance(utf8_bom.len);
    return tokenizer;
}

fn nextByte(self: *Tokenizer) u8 {
    if (self.index >= self.buffer.len) return 0;
    defer self.advance(1);
    return self.buffer[self.index];
}

fn advance(self: *Tokenizer, n: usize) void {
    if (self.index < self.buffer.len and self.buffer[self.index] == '\n') self.line += 1;
    self.index = @min(self.index + n, self.buffer.len);
}

fn peekByte(self: *const Tokenizer, skip: usize) u8 {
    if (self.index + skip >= self.buffer.len) return 0;
    return self.buffer[self.index + skip];
}

fn peekMatch(self: *const Tokenizer, match: []const u8, skip: usize) bool {
    if (self.index + skip >= self.buffer.len) return false;
    const rest = self.buffer[self.index + skip ..];
    return std.mem.startsWith(u8, rest, match);
}

fn nextIdent(self: *Tokenizer, start: usize) []const u8 {
    while (isIdentChar(self.peekByte(0))) self.advance(1);
    return self.buffer[start..self.index];
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn next(self: *Tokenizer) Token {
    return switch (self.state) {
        .code => self.code(),
        .string_end => {
            self.state = .code;
            defer self.advance(1);
            return .{ .tag = .string_end, .loc = .{ .start = self.index, .end = self.index + 1 } };
        },
        .string, .multiline_string => |s| self.nextString(s == .multiline_string),
        .string_ref, .multiline_string_ref => |s| self.nextStringRef(s == .multiline_string_ref) orelse
            self.nextString(s == .multiline_string_ref),
    };
}

fn stringState(is_multiline: bool) State {
    return if (is_multiline) .multiline_string else .string;
}

/// Lexes one token of a `$a.b` reference, or returns null at its end.
/// Whether a name (`abc` or `@"..."`) starts `offset` bytes ahead.
fn isNameStart(self: *const Tokenizer, offset: usize) bool {
    const c = self.peekByte(offset);
    return isIdentStart(c) or (c == '@' and self.peekByte(offset + 1) == '"');
}

/// Lexes `@"..."` starting at the `@`. The name can't contain `"` or a
/// newline and can't be empty; there are no escapes.
fn rawIdentifier(self: *Tokenizer) Token.Tag {
    const name_start = self.index + 2;
    self.advance(2);
    while (true) switch (self.peekByte(0)) {
        '"' => {
            const empty = self.index == name_start;
            self.advance(1);
            return if (empty) .invalid else .identifier;
        },
        '\n' => return .invalid,
        0 => if (self.index >= self.buffer.len) return .invalid else self.advance(1),
        else => self.advance(1),
    };
}

fn nextStringRef(self: *Tokenizer, is_multiline: bool) ?Token {
    const start = self.index;
    const c = self.peekByte(0);
    const tag: Token.Tag = blk: {
        if (c == '$') {
            self.advance(1);
            // A `$` without a name is a lone `string_ref`; the parser reports it.
            if (!self.isNameStart(0)) self.state = stringState(is_multiline);
            break :blk .string_ref;
        }
        if (isIdentStart(c)) {
            _ = self.nextIdent(start);
            break :blk .identifier;
        }
        if (self.isNameStart(0)) break :blk self.rawIdentifier();
        // A `.` only continues the reference if a name follows.
        if (c == '.' and self.isNameStart(1)) {
            self.advance(1);
            break :blk .period;
        }
        // Anything else ends the reference. A `#` ends it explicitly and is
        // dropped, so `$a#.b` references `a` followed by the text `.b`.
        if (c == '#') self.advance(1);
        self.state = stringState(is_multiline);
        return null;
    };
    return .{ .tag = tag, .loc = .{ .start = start, .end = self.index } };
}

/// Lexes text up to the next `$`, the end of the string or the end of the line.
fn nextString(self: *Tokenizer, is_multiline: bool) Token {
    const start = self.index;
    var is_escaped = false;
    const tag: Token.Tag = while (true) {
        const c = self.peekByte(0);
        if (c == '\n' or (c == 0 and self.index >= self.buffer.len)) {
            // A `"` string must end on its line.
            if (!is_multiline) {
                self.state = .code;
                break .invalid;
            }
            // Text before the end of the line comes first; the next call
            // starts here again and returns the end token.
            if (start != self.index) break .string_text;
            self.state = .code;
            break .multiline_string_end;
        }
        if (is_escaped) {
            is_escaped = false;
            self.advance(1);
            continue;
        }
        switch (c) {
            '\\' => is_escaped = true,
            '"' => if (!is_multiline) {
                if (start == self.index) {
                    self.state = .code;
                    self.advance(1);
                    return .{ .tag = .string_end, .loc = .{ .start = start, .end = self.index } };
                }
                self.state = .string_end;
                break .string_text;
            },
            '$' => {
                self.state = if (is_multiline) .multiline_string_ref else .string_ref;
                if (start != self.index) break .string_text;
                // Always a token: `$` is the first byte.
                return self.nextStringRef(is_multiline).?;
            },
            // A NUL byte inside the string.
            0 => {
                self.state = .code;
                break .invalid;
            },
            else => {},
        }
        self.advance(1);
    };
    return .{ .tag = tag, .loc = .{ .start = start, .end = self.index } };
}

fn code(self: *Tokenizer) Token {
    // Skip whitespace and plain comments.
    while (true) {
        switch (self.peekByte(0)) {
            ' ', '\t', '\r', '\n' => self.advance(1),
            '/' => {
                if (self.peekByte(1) != '/') break;
                const c = self.peekByte(2);
                // `//!` and `///` (but not `////`) are doc comments.
                if (c == '!' or (c == '/' and self.peekByte(3) != '/')) break;
                self.skipLine();
            },
            else => break,
        }
    }

    const start = self.index;
    const tag: Token.Tag = switch (self.nextByte()) {
        0 => if (start == self.buffer.len)
            return .{ .tag = .eof, .loc = .{ .start = start, .end = start } }
        else
            .invalid,
        'a'...'z', 'A'...'Z', '_' => Token.getKeyword(self.nextIdent(start)) orelse .identifier,
        '0'...'9' => |first| self.nextNumber(first),
        '"' => blk: {
            self.state = .string;
            break :blk .string_start;
        },
        '/' => blk: {
            if (self.peekByte(0) == '/') {
                const tag: Token.Tag = if (self.peekByte(1) == '!')
                    .container_doc_comment
                else
                    .doc_comment;
                self.skipLine();
                break :blk tag;
            }
            break :blk .slash;
        },
        '{' => .l_brace,
        '}' => .r_brace,
        '\\' => blk: {
            if (self.peekByte(0) != '\\') break :blk .invalid;
            self.advance(1);
            self.state = .multiline_string;
            break :blk .multiline_string_start;
        },
        '@' => blk: {
            if (self.peekByte(0) != '"') break :blk .invalid;
            // `nextByte` consumed the `@`.
            self.index -= 1;
            break :blk self.rawIdentifier();
        },
        '#' => blk: {
            if (!self.peekMatch("\\\\", 0)) break :blk .invalid;
            self.skipLine();
            break :blk .raw_string_line;
        },
        '[' => .l_bracket,
        ']' => .r_bracket,
        '(' => .l_paren,
        ')' => .r_paren,
        ',' => .comma,
        ':' => .colon,
        '.' => .period,
        '+' => .plus,
        '-' => .minus,
        '*' => .asterisk,
        '%' => .percent,
        '=' => switch (self.peekByte(0)) {
            '=' => self.double(.equal_equal),
            '>' => self.double(.fat_arrow),
            else => .invalid,
        },
        '!' => if (self.peekByte(0) == '=') self.double(.bang_equal) else .bang,
        '<' => if (self.peekByte(0) == '=') self.double(.angle_bracket_left_equal) else .angle_bracket_left,
        '>' => if (self.peekByte(0) == '=') self.double(.angle_bracket_right_equal) else .angle_bracket_right,
        else => blk: {
            // Skip a whole UTF-8 sequence so the error points at one character.
            // `nextByte` already consumed the first byte.
            const len = std.unicode.utf8ByteSequenceLength(self.buffer[start]) catch 1;
            self.advance(len - 1);
            break :blk .invalid;
        },
    };
    return .{ .tag = tag, .loc = .{ .start = start, .end = self.index } };
}

fn double(self: *Tokenizer, tag: Token.Tag) Token.Tag {
    self.advance(1);
    return tag;
}

/// Skips to the end of the line, not including the newline.
fn skipLine(self: *Tokenizer) void {
    while (self.index < self.buffer.len and self.buffer[self.index] != '\n') self.index += 1;
}

fn nextNumber(self: *Tokenizer, first: u8) Token.Tag {
    const second = self.peekByte(0);
    if (first == '0' and (second == 'x' or second == 'o' or second == 'b')) {
        // Prefixed literals take no unit. Digits are validated by the parser.
        self.advance(1);
        while (isIdentChar(self.peekByte(0))) self.advance(1);
        return .number_literal;
    }

    self.digits();
    if (self.peekByte(0) == '.' and std.ascii.isDigit(self.peekByte(1))) {
        self.advance(1);
        self.digits();
    }
    if (self.peekByte(0) == 'e' or self.peekByte(0) == 'E') {
        // Only an exponent if digits follow; otherwise `e...` is a unit.
        var i: usize = 1;
        if (self.peekByte(1) == '+' or self.peekByte(1) == '-') i += 1;
        if (std.ascii.isDigit(self.peekByte(i))) {
            self.advance(i);
            self.digits();
        }
    }
    return .number_literal;
}

fn digits(self: *Tokenizer) void {
    while (std.ascii.isDigit(self.peekByte(0)) or self.peekByte(0) == '_') self.advance(1);
}

// ---------------------------------------------------------------------------
// Tests

fn testTokenize(source: [:0]const u8, expected: []const Token.Tag) !void {
    var tokenizer = Tokenizer.init(source);
    for (expected) |tag| {
        const token = tokenizer.next();
        try std.testing.expectEqual(tag, token.tag);
    }
    const last = tokenizer.next();
    try std.testing.expectEqual(Token.Tag.eof, last.tag);
    try std.testing.expectEqual(source.len, last.loc.start);
}

fn testTexts(source: [:0]const u8, expected: []const []const u8) !void {
    var tokenizer = Tokenizer.init(source);
    for (expected) |text| {
        const token = tokenizer.next();
        try std.testing.expectEqualStrings(text, source[token.loc.start..token.loc.end]);
    }
    try std.testing.expectEqual(Token.Tag.eof, tokenizer.next().tag);
}

test "fields and comments" {
    try testTokenize(
        \\// comment
        \\meta{
        \\  name: "x", // trailing
        \\}
    , &.{ .identifier, .l_brace, .identifier, .colon, .string_start, .string_text, .string_end, .comma, .r_brace });
}

test "doc comments" {
    try testTokenize(
        \\//! doc
        \\/// field doc
        \\//// not a doc comment
        \\a: 1
    , &.{ .container_doc_comment, .doc_comment, .identifier, .colon, .number_literal });
    try testTexts("/// hi\n", &.{"/// hi"});
}

test "keywords and operators" {
    try testTokenize(
        "use if else switch and or orelse true false null",
        &.{ .keyword_use, .keyword_if, .keyword_else, .keyword_switch, .keyword_and, .keyword_or, .keyword_orelse, .keyword_true, .keyword_false, .keyword_null },
    );
    try testTokenize(
        "+ - * / % ! == != < <= > >= => . , : ( ) [ ]",
        &.{ .plus, .minus, .asterisk, .slash, .percent, .bang, .equal_equal, .bang_equal, .angle_bracket_left, .angle_bracket_left_equal, .angle_bracket_right, .angle_bracket_right_equal, .fat_arrow, .period, .comma, .colon, .l_paren, .r_paren, .l_bracket, .r_bracket },
    );
}

test "numbers and units" {
    try testTexts("42 1.5 1e3 1.5e-3 1_000 0xff 0b101", &.{ "42", "1.5", "1e3", "1.5e-3", "1_000", "0xff", "0b101" });
    // A unit is an identifier directly after the number; the parser joins them.
    try testTokenize("69pt", &.{ .number_literal, .identifier });
    try testTexts("69pt 2em 1.5cm", &.{ "69", "pt", "2", "em", "1.5", "cm" });
    // `e` without digits is a unit, not an exponent.
    try testTexts("3e 2em 1e+", &.{ "3", "e", "2", "em", "1", "e", "+" });
    try testTexts("5cm2", &.{ "5", "cm2" });
    // `1.foo` is member access, not a fraction.
    try testTokenize("1.foo", &.{ .number_literal, .period, .identifier });
}

test "string references" {
    try testTexts(
        \\"$meta.name-$meta.version"
    , &.{ "\"", "$", "meta", ".", "name", "-", "$", "meta", ".", "version", "\"" });
    try testTokenize(
        \\"$a"
    , &.{ .string_start, .string_ref, .identifier, .string_end });
    // A trailing `.` is text, not part of the path.
    try testTexts(
        \\"see $a.b."
    , &.{ "\"", "see ", "$", "a", ".", "b", ".", "\"" });
    // `#` ends the reference and is dropped.
    try testTexts(
        \\"$this.is#.a.reference"
    , &.{ "\"", "$", "this", ".", "is", ".a.reference", "\"" });
    try testTexts(
        \\"$a#"
    , &.{ "\"", "$", "a", "\"" });
    // Two references in a row.
    try testTexts(
        \\"$a$b"
    , &.{ "\"", "$", "a", "$", "b", "\"" });
}

test "string escapes" {
    try testTexts(
        \\"\$42 \" \\"
    , &.{ "\"", "\\$42 \\\" \\\\", "\"" });
    try testTokenize(
        \\""
    , &.{ .string_start, .string_end });
    // A `$` without a name is a lone string_ref; the parser reports it.
    try testTokenize(
        \\"5$"
    , &.{ .string_start, .string_text, .string_ref, .string_end });
    try testTokenize(
        \\"$ x"
    , &.{ .string_start, .string_ref, .string_text, .string_end });
}

test "multiline strings" {
    try testTokenize(
        \\text:
        \\  \\first "line"
        \\  \\second
        \\,
    , &.{ .identifier, .colon, .multiline_string_start, .string_text, .multiline_string_end, .multiline_string_start, .string_text, .multiline_string_end, .comma });
    try testTexts(
        \\\\a "b" \n \$x $ref.x y
    , &.{ "\\\\", "a \"b\" \\n \\$x ", "$", "ref", ".", "x", " y", "" });
    // Lines may end right after a reference, be empty, or end at EOF.
    try testTokenize("\\\\$a\nb", &.{ .multiline_string_start, .string_ref, .identifier, .multiline_string_end, .identifier });
    try testTokenize("\\\\$\nb", &.{ .multiline_string_start, .string_ref, .multiline_string_end, .identifier });
    try testTokenize("\\\\\nb", &.{ .multiline_string_start, .multiline_string_end, .identifier });
    try testTokenize("\\\\a", &.{ .multiline_string_start, .string_text, .multiline_string_end });
    try testTokenize("\\\\", &.{ .multiline_string_start, .multiline_string_end });
    try testTokenize("\\", &.{.invalid});
}

test "raw strings" {
    try testTokenize(
        \\a:
        \\  #\\C:\path\$x "q" ${ 1 }
        \\  #\\second
        \\,
    , &.{ .identifier, .colon, .raw_string_line, .raw_string_line, .comma });
    // The newline is not part of the token.
    try testTexts("#\\\\raw $a\nb", &.{ "#\\\\raw $a", "b" });
    try testTokenize("# a", &.{ .invalid, .identifier });
    try testTokenize("#\\a", &.{ .invalid, .invalid, .identifier });
}

test "raw identifiers" {
    try testTexts("@\"a b\": @\"if\"", &.{ "@\"a b\"", ":", "@\"if\"" });
    // Keywords written as `@"..."` are plain identifiers.
    try testTokenize("@\"if\"", &.{.identifier});
    try testTokenize("@\"\"", &.{.invalid});
    try testTokenize("@\"abc\nx", &.{ .invalid, .identifier });
    try testTokenize("@x", &.{ .invalid, .identifier });
    // In references too.
    try testTexts("\"$@\"a-b\".c x\"", &.{ "\"", "$", "@\"a-b\"", ".", "c", " x", "\"" });
    try testTexts("\"$a.@\"b c\"\"", &.{ "\"", "$", "a", ".", "@\"b c\"", "\"" });
}

test "unterminated string" {
    try testTokenize("a: \"abc\nb: 1", &.{ .identifier, .colon, .string_start, .invalid, .identifier, .colon, .number_literal });
    try testTokenize("\"abc", &.{ .string_start, .invalid });
    try testTokenize("\"$a\nb", &.{ .string_start, .string_ref, .identifier, .invalid, .identifier });
}

test "invalid characters" {
    try testTokenize("a # b", &.{ .identifier, .invalid, .identifier });
    try testTexts("ä b", &.{ "ä", "b" });
    try testTokenize("a = b", &.{ .identifier, .invalid, .identifier });
    // Invalid characters at the end of the input.
    try testTokenize("a@", &.{ .identifier, .invalid });
    try testTokenize("a=", &.{ .identifier, .invalid });
}

test "line numbers" {
    const source =
        \\a: 1
        \\/// doc
        \\
        \\b: "x"
        \\c:
        \\  \\$x
        \\  #\\raw
        \\d
    ;
    const expected = [_]struct { []const u8, usize }{
        .{ "a", 0 },        .{ ":", 0 }, .{ "1", 0 },
        .{ "/// doc", 1 },  .{ "b", 3 }, .{ ":", 3 },
        .{ "\"", 3 },       .{ "x", 3 }, .{ "\"", 3 },
        .{ "c", 4 },        .{ ":", 4 }, .{ "\\\\", 5 },
        .{ "$", 5 },        .{ "x", 5 }, .{ "", 5 },
        .{ "#\\\\raw", 6 }, .{ "d", 7 },
    };
    var tokenizer = Tokenizer.init(source);
    for (expected) |e| {
        const token = tokenizer.next();
        try std.testing.expectEqualStrings(e[0], source[token.loc.start..token.loc.end]);
        try std.testing.expectEqual(e[1], tokenizer.line);
    }
    try std.testing.expectEqual(Token.Tag.eof, tokenizer.next().tag);
}

test "showcase file has no invalid tokens" {
    const source = @embedFile("test.sdn");
    var tokenizer = Tokenizer.init(source);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .invalid) {
            std.debug.print("invalid token at byte {d}: '{s}'\n", .{ token.loc.start, source[token.loc.start..token.loc.end] });
            return error.InvalidToken;
        }
        if (token.tag == .eof) break;
    }
}
