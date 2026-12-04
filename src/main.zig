const std = @import("std");
const Io = std.Io;
const sdn = @import("sdn");

const usage =
    \\Usage: sdn <command> [args]
    \\
    \\Commands:
    \\  check <file>    Report syntax errors
    \\  ast <file>      Print the syntax tree
    \\  tokens <file>   Print the tokens of a file
    \\
;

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

    const command = args[1];
    const Command = enum { tokens, ast, check };
    const cmd = std.meta.stringToEnum(Command, command) orelse
        fatal("unknown command '{s}'\n{s}", .{ command, usage });
    if (args.len != 3) fatal("usage: sdn {s} <file>", .{command});

    const path = args[2];
    const source = Io.Dir.cwd().readFileAllocOptions(io, path, arena, .unlimited, .of(u8), 0) catch |err|
        fatal("cannot read '{s}': {t}", .{ path, err });

    switch (cmd) {
        .tokens => try dumpTokens(out, source),
        .ast, .check => {
            var tree = try sdn.Ast.parse(arena, source);
            if (cmd == .ast) try tree.dump(out);
            try out.flush();
            if (tree.errors.len != 0) {
                try printErrors(io, tree, path);
                std.process.exit(1);
            }
        },
    }
}

fn printErrors(io: Io, tree: sdn.Ast, path: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var stderr_writer: Io.File.Writer = .init(.stderr(), io, &buffer);
    const w = &stderr_writer.interface;
    for (tree.errors) |err| {
        const loc = tree.tokenLocation(err.token);
        try w.print("{s}:{d}:{d}: error: ", .{ path, loc.line + 1, loc.column + 1 });
        try tree.renderError(err, w);
        try w.writeByte('\n');
        // Show the line with a caret under the error.
        try w.print("{s}\n", .{tree.source[loc.line_start..loc.line_end]});
        try w.splatByteAll(' ', loc.column);
        try w.writeAll("^\n");
    }
    try w.flush();
}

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
