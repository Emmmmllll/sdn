//! Name resolution. Works out what each name in a document refers to and
//! reports unknown names, fields, libraries and units.
//!
//! Lookup rules (see Claude.md):
//! - The first name of a path is a `use` binding of the current object or an
//!   enclosing one (innermost first), otherwise a root field.
//! - The rest of the path is followed statically through object literals,
//!   `use` bindings and libraries. Where the value is only known at runtime
//!   (call results, `if`, ...), resolution stops without an error; the
//!   evaluator checks those paths.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Ast = @import("Ast.zig");
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Module = @import("Module.zig");
const methods = @import("methods.zig");

const Sema = @This();

tree: *const Ast,
/// What a node refers to, indexed by node. Set for `identifier`,
/// `field_access` and `unit_literal` nodes that resolved statically;
/// `.none` everywhere else.
targets: []const Target,
errors: []const Error,

pub const Target = union(enum) {
    none,
    /// A `field` node.
    field: Node.Index,
    /// A `use` node.
    use: Node.Index,
    /// A member of a library, e.g. `pow` in `std.math.pow`.
    member: *const Module.Member,
    /// A library named directly, e.g. `std` in `x: use std.os` without a
    /// `use std` binding.
    module: *const Module,
    /// A `lambda_param` node: a parameter of an enclosing lambda.
    param: Node.Index,
};

pub const Error = struct {
    tag: Tag,
    /// The offending name.
    token: TokenIndex,
    /// For `no_members`: what kind of value it is ("a string").
    kind: []const u8 = "",

    pub const Tag = enum {
        unknown_name,
        unknown_library,
        unknown_member,
        no_members,
        unknown_unit,
        not_a_unit,
        duplicate_field,
        duplicate_use,
        use_shadows_root_field,
    };
};

pub const Options = struct {
    /// Libraries documents can import with `use name`.
    libraries: []const Module.Named = &.{},
};

pub fn analyze(gpa: Allocator, tree: *const Ast, options: Options) Allocator.Error!Sema {
    const node_count = tree.nodes.len;
    var a: Analyzer = .{
        .gpa = gpa,
        .tree = tree,
        .libraries = options.libraries,
        .targets = try gpa.alloc(Target, node_count),
        .resolve_state = try gpa.alloc(State, node_count),
        .statics = try gpa.alloc(StaticSlot, node_count),
        .container_of = try gpa.alloc(Node.Index, node_count),
        .lambda_of = try gpa.alloc(Node.Index, node_count),
        .library_fallback = try .initEmpty(gpa, node_count),
    };
    defer a.deinit();
    errdefer gpa.free(a.targets);
    @memset(a.targets, .none);
    @memset(a.resolve_state, .unvisited);
    @memset(a.statics, .unvisited);
    // Nodes from failed parse attempts are not reachable from the root;
    // they keep this marker and are skipped.
    @memset(a.container_of, unreached);

    try a.collect(0, 0, 0);
    try a.checkRootCollisions();

    const tags = tree.nodes.items(.tag);
    for (tags, 0..) |tag, i| {
        const node: Node.Index = @intCast(i);
        if (a.container_of[node] == unreached) continue;
        switch (tag) {
            .identifier, .field_access, .unit_literal => _ = try a.resolve(node),
            // `use name` without a value imports a library.
            .use => if (tree.nodes.items(.data)[node].lhs == 0) {
                _ = try a.staticOfDecl(node);
            },
            else => {},
        }
    }

    const errors = try a.errors.toOwnedSlice(gpa);
    std.mem.sort(Error, errors, {}, struct {
        fn lessThan(_: void, lhs: Error, rhs: Error) bool {
            return lhs.token < rhs.token;
        }
    }.lessThan);

    return .{ .tree = tree, .targets = a.targets, .errors = errors };
}

pub fn deinit(sema: *Sema, gpa: Allocator) void {
    gpa.free(sema.targets);
    gpa.free(sema.errors);
    sema.* = undefined;
}

pub fn renderError(sema: Sema, err: Error, w: *Writer) Writer.Error!void {
    const name = sema.tree.tokenSlice(err.token);
    switch (err.tag) {
        .unknown_name => try w.print("unknown name '{s}'", .{name}),
        .unknown_library => try w.print("unknown library '{s}'", .{name}),
        .unknown_member => try w.print("no field or member named '{s}'", .{name}),
        .no_members => try w.print("{s} has no field or method '{s}'", .{ err.kind, name }),
        .unknown_unit => try w.print("unknown unit '{s}', bind it with 'use {s}: ...'", .{ name, name }),
        .not_a_unit => try w.print("'{s}' is not a unit", .{name}),
        .duplicate_field => try w.print("duplicate field '{s}'", .{name}),
        .duplicate_use => try w.print("duplicate use '{s}'", .{name}),
        .use_shadows_root_field => try w.print("'{s}' is also a root field, give the use a different name", .{name}),
    }
}

// ---------------------------------------------------------------------------

const State = enum { unvisited, in_progress, done };

const unreached = std.math.maxInt(Node.Index);

/// What is statically known about the value of an expression.
const Static = union(enum) {
    /// Only known at runtime.
    dynamic,
    /// An object literal node.
    object: Node.Index,
    module: *const Module,
    /// A library member that isn't a library (function, unit, constant).
    member: *const Module.Member,
    /// A literal: the kind name for messages, and which methods it has.
    value: struct { kind: []const u8, methods: ?methods.Receiver = null },
};

const StaticSlot = union(enum) {
    unvisited,
    in_progress,
    done: Static,
};

/// Names declared directly in an object (or the root).
const Scope = struct {
    fields: std.StringHashMapUnmanaged(Node.Index) = .empty,
    uses: std.StringHashMapUnmanaged(Node.Index) = .empty,
};

const Analyzer = struct {
    gpa: Allocator,
    tree: *const Ast,
    libraries: []const Module.Named,
    targets: []Target,
    resolve_state: []State,
    /// Memoized static values of `field` and `use` nodes.
    statics: []StaticSlot,
    /// The object (or root, 0) each node is in.
    container_of: []Node.Index,
    /// The innermost lambda each node is in (0 for none).
    lambda_of: []Node.Index,
    /// Identifiers that start a `use a.b` expression path. They may name a
    /// library directly.
    library_fallback: std.DynamicBitSetUnmanaged,
    scopes: std.AutoHashMapUnmanaged(Node.Index, Scope) = .empty,
    errors: std.ArrayList(Error) = .empty,

    fn deinit(a: *Analyzer) void {
        var it = a.scopes.valueIterator();
        while (it.next()) |scope| {
            scope.fields.deinit(a.gpa);
            scope.uses.deinit(a.gpa);
        }
        a.scopes.deinit(a.gpa);
        a.errors.deinit(a.gpa);
        a.library_fallback.deinit(a.gpa);
        a.gpa.free(a.container_of);
        a.gpa.free(a.lambda_of);
        a.gpa.free(a.statics);
        a.gpa.free(a.resolve_state);
    }

    fn fail(a: *Analyzer, tag: Error.Tag, token: TokenIndex) Allocator.Error!void {
        try a.errors.append(a.gpa, .{ .tag = tag, .token = token });
    }

    fn nameOf(a: *const Analyzer, token: TokenIndex) []const u8 {
        return a.tree.identifierName(token);
    }

    fn mainToken(a: *const Analyzer, node: Node.Index) TokenIndex {
        return a.tree.nodes.items(.main_token)[node];
    }

    fn data(a: *const Analyzer, node: Node.Index) Node.Data {
        return a.tree.nodes.items(.data)[node];
    }

    // -- Pass 1: containers and scopes ---------------------------------------

    fn collect(a: *Analyzer, node: Node.Index, container: Node.Index, lambda: Node.Index) Allocator.Error!void {
        const tag = a.tree.nodes.items(.tag)[node];
        a.container_of[node] = container;
        a.lambda_of[node] = lambda;
        const inner_lambda = if (tag == .lambda or tag == .lambda_variadic) node else lambda;

        var inner = container;
        switch (tag) {
            .root => {
                inner = 0;
                try a.buildScope(0, a.tree.rootItems());
            },
            .root_list => try a.scopes.put(a.gpa, 0, .{}),
            .object => {
                inner = node;
                try a.buildScope(node, a.tree.containerItems(node));
            },
            .use_expr, .use_directive => {
                // Find the first identifier of the path; it may name a library.
                var start = a.data(node).lhs;
                while (true) switch (a.tree.nodes.items(.tag)[start]) {
                    .field_access, .call, .call_object, .index => start = a.data(start).lhs,
                    else => break,
                };
                if (a.tree.nodes.items(.tag)[start] == .identifier) a.library_fallback.set(start);
            },
            else => {},
        }

        var it = a.tree.children(node);
        while (it.next()) |child| try a.collect(child, inner, inner_lambda);
    }

    fn buildScope(a: *Analyzer, container: Node.Index, items: []const Node.Index) Allocator.Error!void {
        var scope: Scope = .{};
        errdefer {
            scope.fields.deinit(a.gpa);
            scope.uses.deinit(a.gpa);
        }
        for (items) |item| {
            // Directives bind no name.
            if (a.tree.nodes.items(.tag)[item] == .use_directive) continue;
            const is_use = a.tree.nodes.items(.tag)[item] == .use;
            const name_token = if (is_use) a.mainToken(item) + 1 else a.mainToken(item);
            const map = if (is_use) &scope.uses else &scope.fields;
            const entry = try map.getOrPut(a.gpa, a.nameOf(name_token));
            if (entry.found_existing) {
                try a.fail(if (is_use) .duplicate_use else .duplicate_field, name_token);
            } else {
                entry.value_ptr.* = item;
            }
        }
        try a.scopes.put(a.gpa, container, scope);
    }

    fn checkRootCollisions(a: *Analyzer) Allocator.Error!void {
        const root_fields = &a.scopes.getPtr(0).?.fields;
        var it = a.scopes.valueIterator();
        while (it.next()) |scope| {
            var uses = scope.uses.iterator();
            while (uses.next()) |entry| {
                if (root_fields.contains(entry.key_ptr.*)) {
                    try a.fail(.use_shadows_root_field, a.mainToken(entry.value_ptr.*) + 1);
                }
            }
        }
    }

    // -- Lookup ---------------------------------------------------------------

    fn lookupUse(a: *const Analyzer, name: []const u8, container: Node.Index) ?Node.Index {
        var c = container;
        while (true) {
            if (a.scopes.getPtr(c)) |scope| {
                if (scope.uses.get(name)) |use| return use;
            }
            if (c == 0) return null;
            c = a.container_of[c];
        }
    }

    fn lookup(a: *const Analyzer, name: []const u8, container: Node.Index) ?Target {
        if (a.lookupUse(name, container)) |use| return .{ .use = use };
        if (a.scopes.getPtr(0).?.fields.get(name)) |field| return .{ .field = field };
        return null;
    }

    fn findLibrary(a: *const Analyzer, name: []const u8) ?*const Module {
        for (a.libraries) |lib| {
            if (std.mem.eql(u8, lib.name, name)) return lib.module;
        }
        return null;
    }

    // -- Pass 2: resolution ---------------------------------------------------

    fn resolve(a: *Analyzer, node: Node.Index) Allocator.Error!Target {
        switch (a.resolve_state[node]) {
            .done => return a.targets[node],
            // Reached through its own path; the evaluator reports real cycles.
            .in_progress => return .none,
            .unvisited => {},
        }
        a.resolve_state[node] = .in_progress;
        const target = try a.resolveUncached(node);
        a.targets[node] = target;
        a.resolve_state[node] = .done;
        return target;
    }

    fn resolveUncached(a: *Analyzer, node: Node.Index) Allocator.Error!Target {
        const main_token = a.mainToken(node);
        switch (a.tree.nodes.items(.tag)[node]) {
            .identifier => {
                const name = a.nameOf(main_token);
                // Parameters of enclosing lambdas come first.
                var lambda = a.lambda_of[node];
                while (lambda != 0) : (lambda = a.lambda_of[lambda]) {
                    const params = a.tree.extraData(a.data(lambda).lhs, Node.Lambda);
                    for (a.tree.extraRange(params.params_start, params.params_end)) |param| {
                        if (std.mem.eql(u8, a.nameOf(a.mainToken(param)), name)) return .{ .param = param };
                    }
                }
                if (a.lookup(name, a.container_of[node])) |target| return target;
                if (a.library_fallback.isSet(node)) {
                    if (a.findLibrary(name)) |lib| return .{ .module = lib };
                }
                try a.fail(.unknown_name, main_token);
                return .none;
            },
            .field_access => {
                const d = a.data(node);
                return a.memberOf(try a.staticOfExpr(d.lhs), d.rhs);
            },
            .unit_literal => {
                const unit_token = main_token + 1;
                const use = a.lookupUse(a.nameOf(unit_token), a.container_of[node]) orelse {
                    try a.fail(.unknown_unit, unit_token);
                    return .none;
                };
                switch (try a.staticOfDecl(use)) {
                    .dynamic => {},
                    .member => |m| if (m.value != .unit) try a.fail(.not_a_unit, unit_token),
                    else => try a.fail(.not_a_unit, unit_token),
                }
                return .{ .use = use };
            },
            else => unreachable,
        }
    }

    /// Resolves `.name` on a value.
    fn memberOf(a: *Analyzer, static: Static, name_token: TokenIndex) Allocator.Error!Target {
        const name = a.nameOf(name_token);
        switch (static) {
            .dynamic => return .none,
            .object => |object| {
                // `use` bindings are private and can't be reached from outside.
                if (a.scopes.getPtr(object).?.fields.get(name)) |field| return .{ .field = field };
                if (methods.find(.object, name) != null) return .none;
                try a.fail(.unknown_member, name_token);
                return .none;
            },
            .module => |lib| {
                if (lib.get(name)) |member| return .{ .member = member };
                // It may be a field of the library's own value.
                if (lib.value != null) return .none;
                try a.fail(.unknown_member, name_token);
                return .none;
            },
            .member => |m| {
                switch (m.value) {
                    // Constant objects are checked at runtime.
                    .object => {},
                    // `T.file`: an init of the type.
                    .type => |t| if (t.findInitDecl(name) == null) {
                        try a.errors.append(a.gpa, .{ .tag = .no_members, .token = name_token, .kind = "a type" });
                    },
                    else => if (methods.receiverOf(m.value) == null or methods.find(methods.receiverOf(m.value).?, name) == null) {
                        try a.errors.append(a.gpa, .{ .tag = .no_members, .token = name_token, .kind = m.value.kindName() });
                    },
                }
                return .none;
            },
            .value => |v| {
                if (v.methods) |receiver| if (methods.find(receiver, name) != null) return .none;
                try a.errors.append(a.gpa, .{ .tag = .no_members, .token = name_token, .kind = v.kind });
                return .none;
            },
        }
    }

    fn staticOfExpr(a: *Analyzer, node: Node.Index) Allocator.Error!Static {
        return switch (a.tree.nodes.items(.tag)[node]) {
            .object => .{ .object = node },
            .identifier, .field_access => a.staticOfTarget(try a.resolve(node)),
            .use_expr, .grouped_expression => a.staticOfExpr(a.data(node).lhs),
            .number_literal => .{ .value = .{ .kind = "a number" } },
            .unit_literal => .{ .value = .{ .kind = "a quantity" } },
            .string, .multiline_string, .raw_string => .{ .value = .{ .kind = "a string", .methods = .string } },
            .list => .{ .value = .{ .kind = "a list", .methods = .list } },
            .bool_literal => .{ .value = .{ .kind = "a bool" } },
            .null_literal => .{ .value = .{ .kind = "null" } },
            else => .dynamic,
        };
    }

    fn staticOfTarget(a: *Analyzer, target: Target) Allocator.Error!Static {
        return switch (target) {
            .none, .param => .dynamic,
            .field, .use => |decl| a.staticOfDecl(decl),
            .member => |m| if (m.value == .module) .{ .module = m.value.module } else .{ .member = m },
            .module => |lib| .{ .module = lib },
        };
    }

    /// The static value of a `field` or `use` node.
    fn staticOfDecl(a: *Analyzer, decl: Node.Index) Allocator.Error!Static {
        switch (a.statics[decl]) {
            .done => |static| return static,
            .in_progress => return .dynamic,
            .unvisited => {},
        }
        a.statics[decl] = .in_progress;

        const value = a.data(decl).lhs;
        const static: Static = if (value != 0) try a.staticOfExpr(value) else blk: {
            // `use name` imports a library.
            const name_token = a.mainToken(decl) + 1;
            if (a.findLibrary(a.nameOf(name_token))) |lib| break :blk .{ .module = lib };
            try a.fail(.unknown_library, name_token);
            break :blk .dynamic;
        };
        a.statics[decl] = .{ .done = static };
        return static;
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const stdlib = @import("stdlib.zig");

const TestResult = struct {
    tree: Ast,
    sema: Sema,
    lib: Module,

    fn deinit(r: *TestResult) void {
        r.sema.deinit(testing.allocator);
        r.tree.deinit(testing.allocator);
        r.lib.deinit(testing.allocator);
    }
};

/// Parses and analyzes `source` with the default std library. `result`
/// must stay in place because `sema` points to `result.tree`.
fn testAnalyze(result: *TestResult, source: [:0]const u8) !void {
    const gpa = testing.allocator;
    result.lib = try stdlib.createStdLibrary(gpa);
    errdefer result.lib.deinit(gpa);
    result.tree = try Ast.parse(gpa, source);
    errdefer result.tree.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), result.tree.errors.len);
    result.sema = try analyze(gpa, &result.tree, .{ .libraries = &.{.{ .name = "std", .module = &result.lib }} });
}

fn testErrors(source: [:0]const u8, expected: []const Error.Tag) !void {
    var r: TestResult = undefined;
    try testAnalyze(&r, source);
    defer r.deinit();

    const actual = try testing.allocator.alloc(Error.Tag, r.sema.errors.len);
    defer testing.allocator.free(actual);
    for (r.sema.errors, actual) |err, *tag| tag.* = err.tag;
    try testing.expectEqualSlices(Error.Tag, expected, actual);
}

/// The name of the declaration the last path node in the source refers to.
fn testTarget(source: [:0]const u8, expected: []const u8) !void {
    var r: TestResult = undefined;
    try testAnalyze(&r, source);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 0), r.sema.errors.len);

    var node = r.tree.nodes.len - 1;
    while (true) : (node -= 1) {
        const tag = r.tree.nodes.items(.tag)[node];
        if (tag == .identifier or tag == .field_access) break;
    }
    const main_tokens = r.tree.nodes.items(.main_token);
    const name = switch (r.sema.targets[node]) {
        .field => |f| r.tree.tokenSlice(main_tokens[f]),
        .use => |u| r.tree.tokenSlice(main_tokens[u] + 1),
        .member => |m| m.doc,
        .module => |l| l.doc,
        .param => |p| r.tree.tokenSlice(main_tokens[p]),
        .none => "<none>",
    };
    try testing.expectEqualStrings(expected, name);
}

test "names resolve to root fields and use bindings" {
    try testErrors("a: 1, b: a", &.{});
    try testErrors("a: b", &.{.unknown_name});
    // Forward references are fine.
    try testErrors("a: b.c, b: d, d{ c: 1 }", &.{});
    try testTarget("meta{ name: 1 }, x: meta.name", "name");
    try testTarget("use std, x: std", "std");
    // A path through a field that is an alias of another object.
    try testTarget("a{ b: 1 }, c: a, d: c.b", "b");
}

test "use scoping" {
    // Nested `use` is visible inside its object only.
    try testErrors("app{ use x: 1, y: x }, z: x", &.{.unknown_name});
    try testErrors("app{ use x: 1, inner{ y: x } }", &.{});
    // `use` bindings are private.
    try testErrors("util{ use p: 1 }, a: util.p", &.{.unknown_member});
    // Inner bindings win.
    try testTarget("use x: 1, app{ use x: 2, y: x }", "x");
    try testErrors("use a: 1, a: 2", &.{.use_shadows_root_field});
    try testErrors("app{ use a: 1 }, a: 2", &.{.use_shadows_root_field});
}

test "libraries" {
    try testErrors("use std, a: std.math.pow(2, 3)", &.{});
    try testErrors("use std, use m: std.math, a: m.sqrt(2)", &.{});
    try testErrors("use std, a: std.nope", &.{.unknown_member});
    try testErrors("use std, use m: std.math, a: m.nope", &.{.unknown_member});
    try testErrors("use nope", &.{.unknown_library});
    // `use path` as an expression can name a library directly.
    try testErrors("x: use std.math", &.{});
    try testErrors("x: std.math", &.{.unknown_name});
    try testTarget("use std, x: std.math.pow", "`pow(base, exponent)`");
}

test "fields of values that have none" {
    try testErrors("a: 1, b: a.x", &.{.no_members});
    try testErrors("a: \"s\", b: a.nope", &.{.no_members});
    // Lists, strings and objects have methods.
    try testErrors("a: \"s\", b: a.len, c: [1].map, d{}, e: d.keys", &.{});
    try testErrors("use std, a: std.math.pi.x", &.{.no_members});
    // Runtime values are not checked here.
    try testErrors("use std, a: std.math.pow(1, 2).x", &.{});
}

test "units" {
    try testErrors("use std, use pt: std.units.pt, a: 12pt", &.{});
    try testErrors("a: 12pt", &.{.unknown_unit});
    // Units must be `use` bindings, not fields.
    try testErrors("pt: 1, a: 12pt", &.{.unknown_unit});
    try testErrors("use std, use pt: std.math.pi, a: 12pt", &.{.not_a_unit});
    try testErrors("use pt: 1, a: 12pt", &.{.not_a_unit});
    // Nested units are scoped like any `use`.
    try testErrors("use std, a{ use pt: std.units.pt, b: 1pt }, c: 2pt", &.{.unknown_unit});
}

test "string references" {
    try testErrors("meta{ n: 1 }, a: \"$meta.n\"", &.{});
    try testErrors("a: \"$b\"", &.{.unknown_name});
    try testErrors("meta{ n: 1 }, a: \"$meta.x\"", &.{.unknown_member});
    try testErrors("a:\n  \\\\$b\n", &.{.unknown_name});
}

test "duplicates" {
    try testErrors("a: 1, a: 2", &.{.duplicate_field});
    try testErrors("use a: 1, use a: 2", &.{.duplicate_use});
    try testErrors("o{ a: 1, a: 2 }", &.{.duplicate_field});
}

test "cycles are left to the evaluator" {
    try testErrors("a: b.x, b{ x: a }", &.{});
    try testErrors("use a: a", &.{});
}

test "list documents" {
    try testErrors("[ { use x: 1, y: x }, 2 ]", &.{});
    try testErrors("[ x ]", &.{.unknown_name});
}

test "every prefix of the showcase file analyzes without crashing" {
    // Incomplete documents leave nodes from failed parse attempts behind.
    const gpa = testing.allocator;
    var lib = try stdlib.createStdLibrary(gpa);
    defer lib.deinit(gpa);
    const source = @embedFile("test.sdn");
    for (0..source.len + 1) |len| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const prefix = try arena.allocator().dupeSentinel(u8, source[0..len], 0);
        var tree = try Ast.parse(arena.allocator(), prefix);
        _ = try analyze(arena.allocator(), &tree, .{ .libraries = &.{.{ .name = "std", .module = &lib }} });
    }
}
