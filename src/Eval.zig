//! Evaluates a resolved document into a `Value` tree.
//!
//! Evaluation is lazy: a field or `use` binding is evaluated when it is
//! first needed and the result is kept, so fields can reference fields that
//! come later. A binding that needs itself is reported as a cycle.
//!
//! Expects a tree without syntax errors. Names that `Sema` could not
//! resolve fail when they are evaluated.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Token = @import("Tokenizer.zig").Token;
const Sema = @import("Sema.zig");
const Module = @import("Module.zig");
const schema = @import("schema.zig");
const methods = @import("methods.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;

pub const Error = struct {
    token: TokenIndex,
    message: []const u8,
};

pub const Result = struct {
    /// The document: an object for an object document, a list for a list
    /// document. Only meaningful when `errors` is empty.
    value: Value,
    errors: []const Error,
    /// The state of every `field` and `use` node, indexed by node.
    slots: []const Slot,
    /// The first call of every lambda, indexed by node: what its parameters
    /// held and what it gave. Editors show these as the parameter types.
    lambda_calls: []const LambdaCall = &.{},

    /// The value of a `field` or `use` node, if it was evaluated successfully.
    pub fn declValue(result: Result, decl: Node.Index) ?Value {
        return switch (result.slots[decl]) {
            .done => |value| value,
            else => null,
        };
    }
};

pub const Options = struct {
    libraries: []const Module.Named = &.{},
    /// The type of the document (its schema), if known: `.file(...)` in a
    /// field with a known type is resolved right away, so the document can
    /// use the result (`"$out.dir"`).
    expected: ?*const value_types.Type = null,
};

/// Evaluates the whole document. Values and messages are allocated in `arena`.
pub fn evaluate(arena: Allocator, tree: *const Ast, sema: *const Sema, options: Options) Allocator.Error!Result {
    // In the arena, because lambdas keep using it after evaluation (e.g.
    // a library function's `run` called from another document).
    const e = try arena.create(Evaluator);
    e.* = .{
        .arena = arena,
        .tree = tree,
        .sema = sema,
        .libraries = options.libraries,
        .options = options,
        .slots = try arena.alloc(Slot, tree.nodes.len),
        .lambda_calls = try arena.alloc(LambdaCall, tree.nodes.len),
    };
    @memset(e.slots, .unvisited);
    @memset(e.lambda_calls, .{});
    return evaluateAll(e);
}

/// Evaluation kept across passes (see `sdn.passes`). Each `evaluate`
/// keeps the `field` and `use` values that are completely known and were
/// computed only from known values; the rest (pending values, failed
/// slots, values made from pending ones) is evaluated again, so library
/// functions are called again only for those.
pub const State = struct {
    evaluator: *Evaluator,

    /// Values of all passes live in `arena`. `tree`, `sema` and the
    /// libraries must outlive the state, and the libraries must stay the
    /// same objects (their functions are kept in values); pass state through
    /// their userdata.
    pub fn init(arena: Allocator, tree: *const Ast, sema: *const Sema, options: Options) Allocator.Error!State {
        const e = try arena.create(Evaluator);
        e.* = .{
            .arena = arena,
            .tree = tree,
            .sema = sema,
            .libraries = options.libraries,
            .options = options,
            .slots = try arena.alloc(Slot, tree.nodes.len),
            .lambda_calls = try arena.alloc(LambdaCall, tree.nodes.len),
            .tainted = try arena.alloc(bool, tree.nodes.len),
        };
        @memset(e.slots, .unvisited);
        @memset(e.lambda_calls, .{});
        @memset(e.tainted, false);
        return .{ .evaluator = e };
    }

    /// Evaluates the document again. The result's `slots` are the state's:
    /// the next `evaluate` changes them (values and errors stay valid).
    pub fn evaluate(state: State) Allocator.Error!Result {
        const e = state.evaluator;
        for (e.slots, e.tainted) |*slot, *tainted| {
            switch (slot.*) {
                .done => if (!tainted.*) continue,
                .unvisited => continue,
                .in_progress, .failed => {},
            }
            slot.* = .unvisited;
            tainted.* = false;
        }
        e.errors = .empty;
        e.frame = null;
        e.depth = 0;
        e.directive_call = null;
        e.unknown_seen = false;
        return evaluateAll(e);
    }

    /// How many `field` and `use` values the next `evaluate` keeps.
    pub fn kept(state: State) usize {
        var count: usize = 0;
        for (state.evaluator.slots, state.evaluator.tainted) |slot, tainted| {
            if (slot == .done and !tainted) count += 1;
        }
        return count;
    }
};

fn evaluateAll(e: *Evaluator) Allocator.Error!Result {
    const tree = e.tree;
    const value = e.evalRoot() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EvalFailed => Value.null,
    };
    // Unused `use` bindings and `use` directives are evaluated too, so their
    // errors show up.
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .use and tag != .use_directive) continue;
        _ = e.evalDecl(@intCast(i)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.EvalFailed => {},
        };
    }
    return .{ .value = value, .errors = e.errors.items, .slots = e.slots, .lambda_calls = e.lambda_calls };
}

/// Evaluates only the root `use` directives (e.g. `use std.schema{ ... }`).
/// Works on trees with syntax errors, so editors keep the schema while the
/// user is typing.
pub fn evaluateDirectives(arena: Allocator, tree: *const Ast, sema: *const Sema, options: Options) Allocator.Error!Result {
    const e = try arena.create(Evaluator);
    e.* = .{
        .arena = arena,
        .tree = tree,
        .sema = sema,
        .libraries = options.libraries,
        .options = options,
        .slots = try arena.alloc(Slot, tree.nodes.len),
        .lambda_calls = try arena.alloc(LambdaCall, tree.nodes.len),
    };
    @memset(e.slots, .unvisited);
    @memset(e.lambda_calls, .{});
    for (tree.rootItems()) |item| {
        if (tree.nodes.items(.tag)[item] != .use_directive) continue;
        _ = e.evalDecl(item) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.EvalFailed => {},
        };
    }
    return .{ .value = .null, .errors = e.errors.items, .slots = e.slots };
}

const EvalError = error{ EvalFailed, OutOfMemory };

pub const LambdaCall = struct {
    /// One per parameter; for `args => ...` the list of all arguments.
    args: ?[]const Value = null,
    result: ?Value = null,
};

/// The arguments of one lambda call.
const Frame = struct {
    lambda: Node.Index,
    /// One per parameter; for `args => ...` the list of all arguments.
    values: []const Value,
    parent: ?*const Frame,
};

/// A lambda with the arguments of the lambdas around it.
const Closure = struct {
    evaluator: *Evaluator,
    lambda: Node.Index,
    frame: ?*const Frame,
};

const max_depth = 256;

pub const Slot = union(enum) {
    unvisited,
    in_progress,
    done: Value,
    failed,
};

const Evaluator = struct {
    arena: Allocator,
    tree: *const Ast,
    sema: *const Sema,
    libraries: []const Module.Named,
    options: Options,
    /// Memoized values of `field`, `use` and `use_directive` nodes.
    slots: []Slot,
    /// The call node that is the expression of the `use` directive being
    /// evaluated; only it may call a function that returns nothing.
    directive_call: ?Node.Index = null,
    /// The arguments of the lambdas being called, innermost first.
    frame: ?*const Frame = null,
    /// How deeply lambdas are being called, to stop endless recursion.
    depth: usize = 0,
    /// The parent of each node, computed when `options.expected` is used.
    parents: ?[]Node.Index = null,
    lambda_calls: []LambdaCall = &.{},
    errors: std.ArrayList(Error) = .empty,
    /// Only for a `State`: per `field`/`use` node, whether its value was
    /// computed from a value that isn't completely known (a pending value,
    /// or a function result that isn't known yet). Such slots are evaluated
    /// again in the next pass, even when their own value looks known (e.g.
    /// an opaque value made from a pending one).
    tainted: []bool = &.{},
    /// Whether the slot being evaluated saw such a value so far.
    unknown_seen: bool = false,

    fn context(e: *Evaluator) value_types.Context {
        return .{ .arena = e.arena, .evaluator = e, .unknown_seen = if (e.tainted.len != 0) &e.unknown_seen else null };
    }

    fn fail(e: *Evaluator, token: TokenIndex, comptime fmt: []const u8, args: anytype) EvalError {
        try e.errors.append(e.arena, .{ .token = token, .message = try std.fmt.allocPrint(e.arena, fmt, args) });
        return error.EvalFailed;
    }

    fn tag(e: *const Evaluator, node: Node.Index) Node.Tag {
        return e.tree.nodes.items(.tag)[node];
    }

    fn mainToken(e: *const Evaluator, node: Node.Index) TokenIndex {
        return e.tree.nodes.items(.main_token)[node];
    }

    fn data(e: *const Evaluator, node: Node.Index) Node.Data {
        return e.tree.nodes.items(.data)[node];
    }

    fn slice(e: *const Evaluator, token: TokenIndex) []const u8 {
        return e.tree.tokenSlice(token);
    }

    fn nameOf(e: *const Evaluator, token: TokenIndex) []const u8 {
        return e.tree.identifierName(token);
    }

    // -- Declarations ---------------------------------------------------------

    fn evalRoot(e: *Evaluator) EvalError!Value {
        if (e.tag(0) == .root_list) return e.evalExpr(e.data(0).lhs);
        return e.evalObjectItems(e.tree.rootItems());
    }

    /// The value of a `field` or `use` node.
    fn evalDecl(e: *Evaluator, decl: Node.Index) EvalError!Value {
        const name_token = switch (e.tag(decl)) {
            .use => e.mainToken(decl) + 1,
            // A directive has no name; messages point at `use`.
            else => e.mainToken(decl),
        };
        switch (e.slots[decl]) {
            .done => |value| {
                if (e.tainted.len != 0 and e.tainted[decl]) e.unknown_seen = true;
                return value;
            },
            .failed => return error.EvalFailed,
            .in_progress => return e.fail(name_token, "'{s}' depends on itself", .{e.slice(name_token)}),
            .unvisited => {},
        }
        e.slots[decl] = .in_progress;
        // Whether this slot sees values that aren't known, apart from the
        // slot that needs it.
        const outer_seen = e.unknown_seen;
        e.unknown_seen = false;
        defer e.unknown_seen = outer_seen or e.unknown_seen;
        const value_node = e.data(decl).lhs;
        // The call directly in a `use` directive may return nothing.
        const outer_directive = e.directive_call;
        defer e.directive_call = outer_directive;
        e.directive_call = if (e.tag(decl) == .use_directive) value_node else null;
        const result = if (value_node != 0) e.evalExpr(value_node) else e.importLibrary(name_token);
        var value = result catch |err| {
            e.slots[decl] = .failed;
            return err;
        };
        // `.file(...)` meets the field's type from the schema.
        if (e.options.expected != null and e.tag(decl) == .field) if (try e.fieldType(decl)) |t| {
            var ctx = e.context();
            value = schema.resolveInits(&ctx, value, t, .keep) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CallFailed => {
                    e.slots[decl] = .failed;
                    return e.fail(Value.SourceToken.in(ctx.at, e.tree) orelse name_token, "{s}", .{ctx.message orelse "init failed"});
                },
            };
        };
        if (e.tainted.len != 0) {
            // Library members that aren't known yet (`.unknown` values) are
            // no function results; the value itself tells.
            if (!e.unknown_seen) {
                var ctx = e.context();
                if (!try ctx.isKnown(value)) e.unknown_seen = true;
            }
            e.tainted[decl] = e.unknown_seen;
        }
        e.slots[decl] = .{ .done = value };
        return value;
    }

    /// The type a `field` node has in `options.expected`, if known.
    fn fieldType(e: *Evaluator, field: Node.Index) EvalError!?*const value_types.Type {
        const parents = e.parents orelse blk: {
            const parents = try e.arena.alloc(Node.Index, e.tree.nodes.len);
            @memset(parents, 0);
            setParents(e.tree, parents, 0);
            e.parents = parents;
            break :blk parents;
        };
        const container = parents[field];
        const base = if (container == 0) e.options.expected.? else blk: {
            if (e.tag(container) != .object) return null;
            const owner = parents[container];
            if (owner == 0 or e.tag(owner) != .field) return null;
            break :blk try e.fieldType(owner) orelse return null;
        };
        var t = base;
        while (t.kind == .optional) t = t.kind.optional;
        const name = e.nameOf(e.mainToken(field));
        return switch (t.kind) {
            .@"struct" => |fields| for (fields) |f| {
                if (std.mem.eql(u8, f.name, name)) break f.type;
            } else null,
            .map => |element| element,
            else => null,
        };
    }

    fn importLibrary(e: *Evaluator, name_token: TokenIndex) EvalError!Value {
        const name = e.nameOf(name_token);
        for (e.libraries) |lib| {
            if (std.mem.eql(u8, lib.name, name)) return .{ .module = lib.module };
        }
        return e.fail(name_token, "unknown library '{s}'", .{name});
    }

    /// The public fields of an object. Keeps going after a failed field so
    /// all errors are reported.
    fn evalObjectItems(e: *Evaluator, items: []const Node.Index) EvalError!Value {
        var fields: std.ArrayList(Value.Field) = .empty;
        var failed = false;
        for (items) |item| {
            if (e.tag(item) != .field) continue;
            const value = e.evalDecl(item) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.EvalFailed => {
                    failed = true;
                    continue;
                },
            };
            try fields.append(e.arena, .{
                .name = e.nameOf(e.mainToken(item)),
                .value = value,
                .doc = try e.tree.docText(e.arena, item),
            });
        }
        if (failed) return error.EvalFailed;
        return .{ .object = fields.items };
    }

    fn evalTarget(e: *Evaluator, target: Sema.Target, node: Node.Index) EvalError!Value {
        return switch (target) {
            .field, .use => |decl| e.evalDecl(decl),
            .member => |m| m.value,
            .module => |lib| .{ .module = lib },
            .param => |param| e.paramValue(param),
            .none => e.fail(e.mainToken(node), "unknown name '{s}'", .{e.slice(e.mainToken(node))}),
        };
    }

    /// The argument a lambda parameter has in the current call.
    fn paramValue(e: *Evaluator, param: Node.Index) EvalError!Value {
        var frame = e.frame;
        while (frame) |f| : (frame = f.parent) {
            const lambda = e.tree.extraData(e.data(f.lambda).lhs, Node.Lambda);
            const params = e.tree.extraRange(lambda.params_start, lambda.params_end);
            if (std.mem.indexOfScalar(Node.Index, params, param)) |index| return f.values[index];
        }
        // A lambda's body is only evaluated when it is called.
        unreachable;
    }

    /// A lambda as a function value.
    fn makeClosure(e: *Evaluator, node: Node.Index) EvalError!Value {
        const closure = try e.arena.create(Closure);
        closure.* = .{ .evaluator = e, .lambda = node, .frame = e.frame };
        const lambda = e.tree.extraData(e.data(node).lhs, Node.Lambda);
        const count = lambda.params_end - lambda.params_start;
        // `params` only tells the count; the types come from where it is used.
        const params = if (e.tag(node) == .lambda_variadic) null else blk: {
            const list = try e.arena.alloc(*const value_types.Type, count);
            @memset(list, &.any);
            break :blk list;
        };
        const function = try e.arena.create(value_types.Function);
        function.* = .{ .call = callClosure, .userdata = closure, .params = params, .accepts_unknown = true };
        return .{ .function = function };
    }

    fn callLambda(e: *Evaluator, closure: *const Closure, args: []const Value) EvalError!Value {
        const node = closure.lambda;
        const lambda = e.tree.extraData(e.data(node).lhs, Node.Lambda);
        const count = lambda.params_end - lambda.params_start;
        const values: []const Value = if (e.tag(node) == .lambda_variadic) blk: {
            const list = try e.arena.alloc(Value, 1);
            list[0] = .{ .list = try e.arena.dupe(Value, args) };
            break :blk list;
        } else blk: {
            if (args.len != count) return e.fail(e.mainToken(node), "the function expects {d} argument(s), found {d}", .{ count, args.len });
            break :blk try e.arena.dupe(Value, args);
        };
        if (e.depth >= max_depth) return e.fail(e.mainToken(node), "functions call each other too deeply (more than {d} levels)", .{max_depth});
        const first_call = e.lambda_calls[node].args == null;
        if (first_call) e.lambda_calls[node].args = values;

        const frame = try e.arena.create(Frame);
        frame.* = .{ .lambda = node, .values = values, .parent = closure.frame };
        const outer = e.frame;
        e.frame = frame;
        e.depth += 1;
        defer {
            e.frame = outer;
            e.depth -= 1;
        }
        const result = try e.evalExpr(e.data(node).rhs);
        if (first_call) e.lambda_calls[node].result = result;
        return result;
    }

    // -- Expressions ----------------------------------------------------------

    /// Like `evalExpr`, but a library with its own value becomes that value.
    /// Used wherever a plain value is needed (operators, calls, strings).
    fn evalValue(e: *Evaluator, node: Node.Index) EvalError!Value {
        return (try e.evalExpr(node)).resolved();
    }

    fn evalExpr(e: *Evaluator, node: Node.Index) EvalError!Value {
        const main_token = e.mainToken(node);
        const d = e.data(node);
        switch (e.tag(node)) {
            .lambda, .lambda_variadic => return e.makeClosure(node),
            .root, .root_list, .field, .use, .use_directive, .lambda_param, .switch_prong, .multiline_string_line, .string_text, .string_ref => unreachable,

            .number_literal => return switch (try e.parseNumber(main_token)) {
                .int => |i| .{ .int = i },
                .float => |f| .{ .float = f },
            },
            .unit_literal => {
                const number = try e.parseNumber(main_token);
                const unit_token = main_token + 1;
                const unit = try e.evalTarget(e.sema.targets[node], node);
                if (unit != .unit) return e.fail(unit_token, "'{s}' is {s}, not a unit", .{ e.slice(unit_token), unit.kindName() });
                return .{ .quantity = .{ .number = number, .unit = unit.unit } };
            },
            .string => return e.evalString(&.{node}),
            .multiline_string => {
                const lines = e.tree.extraData(d.lhs, Node.SubRange);
                return e.evalString(e.tree.extraRange(lines.start, lines.end));
            },
            .raw_string => {
                var text: std.ArrayList(u8) = .empty;
                var token = d.lhs;
                while (token <= d.rhs) : (token += 1) {
                    if (token != d.lhs) try text.append(e.arena, '\n');
                    try text.appendSlice(e.arena, e.slice(token)["#\\\\".len..]);
                }
                return .{ .string = text.items };
            },
            .bool_literal => return .{ .bool = e.tree.tokenTag(main_token) == .keyword_true },
            .null_literal => return .null,
            .enum_literal => return .{ .enum_literal = e.nameOf(main_token + 1) },
            .identifier => return e.evalTarget(e.sema.targets[node], node),
            .field_access => {
                // Statically resolved paths go straight to their target.
                const target = e.sema.targets[node];
                if (target != .none) return e.evalTarget(target, node);
                return e.member(try e.evalExpr(d.lhs), d.rhs);
            },
            .use_expr, .grouped_expression => return e.evalExpr(d.lhs),
            .object => return e.evalObjectItems(e.tree.containerItems(node)),
            .list => {
                const elements = e.tree.containerItems(node);
                const values = try e.arena.alloc(Value, elements.len);
                var failed = false;
                for (elements, values) |element, *value| {
                    value.* = e.evalExpr(element) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.EvalFailed => blk: {
                            failed = true;
                            break :blk .null;
                        },
                    };
                }
                if (failed) return error.EvalFailed;
                return .{ .list = values };
            },
            .bool_not => {
                const operand = try e.evalValue(d.lhs);
                if (operand == .unknown) {
                    const s = schema.sample(operand.unknown) orelse return unknown_bool;
                    if (s != .bool) return e.fail(main_token, "'!' needs a bool, found {s}", .{s.kindName()});
                    return unknown_bool;
                }
                if (operand != .bool) return e.fail(main_token, "'!' needs a bool, found {s}", .{operand.kindName()});
                return .{ .bool = !operand.bool };
            },
            .negation => return e.negate(try e.evalValue(d.lhs), main_token),
            .binary => return e.evalBinary(node),
            .call => {
                const call = e.tree.extraData(d.rhs, Node.Call);
                const arg_nodes = e.tree.extraRange(call.args_start, call.args_end);
                const args = try e.arena.alloc(Value, arg_nodes.len);
                for (arg_nodes, args) |arg, *value| value.* = try e.evalValue(arg);
                return e.callFunction(node, try e.evalValue(d.lhs), args);
            },
            .call_object => {
                const callee = try e.evalValue(d.lhs);
                const args = try e.arena.alloc(Value, 1);
                args[0] = try e.evalValue(d.rhs);
                return e.callFunction(node, callee, args);
            },
            .index => {
                const base = try e.evalValue(d.lhs);
                const index = try e.evalValue(d.rhs);
                if (base == .unknown or index == .unknown) return unknown;
                if (base != .list) return e.fail(main_token, "cannot index {s}", .{base.kindName()});
                if (index != .int) return e.fail(main_token, "index must be an integer, found {s}", .{index.kindName()});
                if (index.int < 0 or index.int >= base.list.len) {
                    return e.fail(main_token, "index {d} is out of bounds for a list of length {d}", .{ index.int, base.list.len });
                }
                return base.list[@intCast(index.int)];
            },
            .if_expr => {
                const branches = e.tree.extraData(d.rhs, Node.If);
                const cond = try e.evalValue(d.lhs);
                if (cond == .unknown) return unknown;
                if (cond != .bool) return e.fail(main_token, "'if' needs a bool, found {s}", .{cond.kindName()});
                return e.evalExpr(if (cond.bool) branches.then_expr else branches.else_expr);
            },
            .switch_expr => {
                const sw = e.tree.extraData(d.rhs, Node.Switch);
                const subject = try e.plain(try e.evalValue(d.lhs), main_token);
                if (subject == .unknown) return unknown;
                var else_value: ?Node.Index = null;
                for (e.tree.extraRange(sw.prongs_start, sw.prongs_end)) |prong| {
                    const prong_data = e.data(prong);
                    const cases = e.tree.extraData(prong_data.lhs, Node.SubRange);
                    if (cases.start == cases.end) {
                        else_value = prong_data.rhs;
                        continue;
                    }
                    for (e.tree.extraRange(cases.start, cases.end)) |case| {
                        if (eql(subject, try e.plain(try e.evalValue(case), main_token))) return e.evalExpr(prong_data.rhs);
                    }
                }
                if (else_value) |value| return e.evalExpr(value);
                return e.fail(main_token, "no switch prong matches", .{});
            },
        }
    }

    /// The value view of `value` if it is an opaque value with one, else
    /// null. `.unknown`: a pending value, only known in a later pass.
    fn plainOrNull(e: *Evaluator, value: Value, token: TokenIndex) EvalError!?Value {
        var ctx = e.context();
        const view = value.@"opaque".view(&ctx) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CallFailed => return e.fail(token, "{s}", .{ctx.message orelse "the value view failed"}),
        };
        return if (view) |v| v.resolved() else null;
    }

    /// The value view of an opaque value (for `==`, sorting, output);
    /// other values unchanged.
    fn plain(e: *Evaluator, value: Value, token: TokenIndex) EvalError!Value {
        if (value != .@"opaque") return value;
        var ctx = e.context();
        const view = value.@"opaque".view(&ctx) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CallFailed => return e.fail(token, "{s}", .{ctx.message orelse "the value view failed"}),
        };
        return (view orelse return e.fail(token, "{s} has no value", .{value.kindName()})).resolved();
    }

    /// `Type.function` for the signature of `function`, for values only
    /// known at run time: calling it gives an unknown value of its result.
    fn signatureOf(e: *Evaluator, function: *const value_types.Function) EvalError!*const value_types.Type {
        const t = try e.arena.create(value_types.Type);
        t.* = .function(.{ .params = function.params, .returns = function.returns });
        return t;
    }

    /// `name` of a value only known at run time, as far as its type tells.
    fn unknownMember(e: *Evaluator, t: *const value_types.Type, name: []const u8) EvalError!Value {
        switch (t.kind) {
            // A field of a struct type has a known type.
            .@"struct" => |fields| for (fields) |f| {
                if (std.mem.eql(u8, f.name, name)) return .{ .unknown = f.type };
            },
            // The payload, if the field is the one that is set.
            .@"union" => |fields| if (t.explicit) for (fields) |f| {
                if (std.mem.eql(u8, f.name, name)) return .{ .unknown = f.type };
            },
            .@"opaque" => |*info| {
                if (info.findMethod(name)) |m| if (m.value == .function) return .{ .unknown = try e.signatureOf(m.value.function) };
                if (info.value_type) |vt| return e.unknownMember(vt, name);
            },
            .optional => |child| return e.unknownMember(child, name),
            else => {},
        }
        return unknown;
    }

    fn member(e: *Evaluator, base: Value, name_token: TokenIndex) EvalError!Value {
        const name = e.nameOf(name_token);
        switch (base) {
            .unknown => |t| return e.unknownMember(t, name),
            // `T.file`: an init of the type.
            .type => |t| if (t.findInitDecl(name)) |init| return init.value,
            .@"opaque" => |o| {
                // Methods get the value as their first argument.
                if (o.info().findMethod(name)) |m| {
                    if (m.value != .function) return m.value;
                    return methods.bindFirst(e.arena, m.value.function, base);
                }
                // Anything else is read from the value view.
                return e.member(try e.plain(base, name_token), name_token);
            },
            .object => |fields| for (fields) |field| {
                if (std.mem.eql(u8, field.name, name)) return field.value;
            },
            // `u.num` of `.num(5)`: the payload of the field that is set.
            .@"union" => |u| {
                if (std.mem.eql(u8, u.name, name)) return u.val.*;
                return e.fail(name_token, "the union is '.{s}', not '.{s}'", .{ u.name, name });
            },
            .module => |lib| {
                if (lib.get(name)) |m| return m.value;
                // Then the fields of the library's own value.
                if (lib.value) |own| return e.member(own, name_token);
            },
            else => {},
        }
        // Methods: `xs.map(...)`, `name.upper()`, `config.keys()`.
        if (methods.receiverOf(base)) |receiver| if (methods.find(receiver, name)) |method| return methods.bind(e.arena, method, base);
        if (base != .object and base != .module) return e.fail(name_token, "{s} has no field or method '{s}'", .{ base.kindName(), name });
        return e.fail(name_token, "no field or member named '{s}'", .{name});
    }

    fn callFunction(e: *Evaluator, node: Node.Index, callee: Value, args: []const Value) EvalError!Value {
        const token = e.tree.firstToken(node);
        switch (callee) {
            .unknown => |val| {
                // A method of a value only known at run time: its result type.
                return switch (val.kind) {
                    .function => |func| if (func.returns) |ret| .{ .unknown = ret } else unknown,
                    else => unknown,
                };
            },
            .enum_literal => |name| {
                const call = try e.arena.create(Value.InitCall);
                call.* = .{ .name = name, .args = args, .at = .{ .tree = e.tree, .token = e.mainToken(e.data(node).lhs) + 1 } };
                return .{ .init_call = call };
            },
            .type => |t| {
                var ctx = e.context();
                return schema.refine(&ctx, t, args) catch |err| switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.CallFailed => e.fail(token, "{s}", .{ctx.message orelse "invalid type options"}),
                };
            },
            .function => |func| {
                var ctx = e.context();
                // Calling a type refines it: `types.int{ min: 1 }`.
                ctx.userdata = func.userdata;
                if (func.returns) |ret| if (ret.kind == .nothing and e.directive_call != node) {
                    const name = e.tree.tokenSlice(e.tree.lastToken(e.data(node).lhs));
                    const src_start = e.tree.tokens.items(.start)[e.tree.firstToken(e.data(node).lhs)];
                    const src_end = e.tree.tokens.items(.end)[e.tree.lastToken(e.data(node).lhs)];
                    return e.fail(
                        token,
                        "'{s}' returns nothing, it can only be used as `use {s}...`",
                        .{
                            name,
                            e.tree.source[src_start..src_end],
                        },
                    );
                };
                // Declared parameters: the count must match (at least, with `rest`).
                if (func.params) |params| {
                    if (func.rest == null and params.len != args.len)
                        return e.fail(token, "expected {d} argument(s), found {d}", .{ params.len, args.len });
                    if (args.len < params.len)
                        return e.fail(token, "expected at least {d} argument(s), found {d}", .{ params.len, args.len });
                }
                // `.file("x")` arguments meet their parameter types here.
                const call_args = if (func.params != null or func.rest != null) blk: {
                    const params = func.params orelse &.{};
                    const resolved_args = try e.arena.dupe(Value, args);
                    for (resolved_args, 0..) |*arg, i| {
                        const param_type = if (i < params.len) params[i] else func.rest orelse break;
                        arg.* = schema.resolveInits(&ctx, arg.*, param_type, .fail) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.CallFailed => return e.fail(
                                Value.SourceToken.in(ctx.at, e.tree) orelse token,
                                "{s}",
                                .{ctx.message orelse "init failed"},
                            ),
                        };
                    }
                    break :blk resolved_args;
                } else args;
                // A function without declared parameters can't do anything with
                // values that are only known later.
                if (!func.accepts_unknown) for (call_args) |arg| if (arg == .unknown) return unknown;
                const result = func.call(&ctx, call_args) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // Already reported where it happened (in a lambda of this document).
                    error.CallFailed => return if (ctx.reported)
                        error.EvalFailed
                    else
                        e.fail(token, "{s}", .{ctx.message orelse "call failed"}),
                };
                if (e.tainted.len != 0 and !e.unknown_seen and !try ctx.isKnown(result)) e.unknown_seen = true;
                return result;
            },
            else => return e.fail(token, "cannot call {s}", .{callee.kindName()}),
        }
    }

    // -- Numbers --------------------------------------------------------------

    fn parseNumber(e: *Evaluator, token: TokenIndex) EvalError!Value.Number {
        const text = e.slice(token);
        // The parser checked the syntax; only the range can still be wrong.
        const digits = try std.mem.replaceOwned(u8, e.arena, text, "_", "");
        const is_prefixed = digits.len > 2 and digits[0] == '0' and std.ascii.isAlphabetic(digits[1]);
        if (!is_prefixed and std.mem.indexOfAny(u8, digits, ".eE") != null) {
            return .{ .float = std.fmt.parseFloat(f64, digits) catch unreachable };
        }
        const int = std.fmt.parseInt(i64, digits, 0) catch |err| switch (err) {
            error.Overflow => return e.fail(token, "integer '{s}' does not fit into 64 bits", .{text}),
            error.InvalidCharacter => unreachable,
        };
        return .{ .int = int };
    }

    /// `lhs op rhs` where a side is only known later: the operation is tried
    /// on a stand-in value of its type, which finds type errors and the
    /// type of the result (`x * 2` with `x: types.int` is an integer).
    fn unknownBinary(e: *Evaluator, node: Node.Index, lhs: Value, rhs: Value) EvalError!Value {
        const op_token = e.mainToken(node);
        const op = e.tree.tokenTag(op_token);
        const gives_bool = switch (op) {
            .keyword_orelse, .plus, .minus, .asterisk, .slash, .percent => false,
            else => true,
        };
        if (op == .keyword_orelse) return unknown;
        const a = (if (lhs == .unknown) schema.sample(lhs.unknown) else lhs) orelse return if (gives_bool) unknown_bool else unknown;
        const b = (if (rhs == .unknown) schema.sample(rhs.unknown) else rhs) orelse return if (gives_bool) unknown_bool else unknown;
        switch (op) {
            .keyword_and, .keyword_or => {
                for ([_]Value{ a, b }) |side| if (side != .bool) return e.fail(op_token, "'{s}' needs bools, found {s}", .{ e.slice(op_token), side.kindName() });
                return unknown_bool;
            },
            .equal_equal, .bang_equal => return unknown_bool,
            .angle_bracket_left, .angle_bracket_left_equal, .angle_bracket_right, .angle_bracket_right_equal => {
                _ = try e.compare(a, b, op_token);
                return unknown_bool;
            },
            .plus, .minus, .asterisk, .slash, .percent => {
                // A literal 0 divides by zero for every value.
                const result = try e.arithmetic(op, a, b, op_token);
                return .{ .unknown = schema.typeOfValue(result) };
            },
            else => unreachable,
        }
    }

    fn negate(e: *Evaluator, value: Value, token: TokenIndex) EvalError!Value {
        return switch (value) {
            .unknown => |t| blk: {
                if (schema.sample(t)) |s| _ = try e.negate(s, token);
                break :blk value;
            },
            .int => |i| if (i == std.math.minInt(i64)) e.fail(token, "negation overflows", .{}) else .{ .int = -i },
            .float => |f| .{ .float = -f },
            .quantity => |q| .{ .quantity = .{ .number = asNumber(try e.negate(numberValue(q.number), token)).?, .unit = q.unit } },
            else => e.fail(token, "cannot negate {s}", .{value.kindName()}),
        };
    }

    fn evalBinary(e: *Evaluator, node: Node.Index) EvalError!Value {
        const d = e.data(node);
        const op_token = e.mainToken(node);
        const op = e.tree.tokenTag(op_token);
        const lhs = try e.evalValue(d.lhs);
        if (lhs == .unknown) return e.unknownBinary(node, lhs, try e.evalValue(d.rhs));
        switch (op) {
            .keyword_orelse => {
                // `T orelse value` in a schema: a field type with a default.
                if (lhs == .type) {
                    const default = try e.evalValue(d.rhs);
                    var ctx = e.context();
                    return schema.withDefault(&ctx, lhs.type, default) catch |err| switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.CallFailed => e.fail(op_token, "{s}", .{ctx.message orelse "invalid default"}),
                    };
                }
                return if (lhs == .null) e.evalExpr(d.rhs) else lhs;
            },
            .keyword_and, .keyword_or => {
                if (lhs != .bool) return e.fail(op_token, "'{s}' needs bools, found {s}", .{ e.slice(op_token), lhs.kindName() });
                // Short circuit.
                if (lhs.bool == (op == .keyword_or)) return lhs;
                const rhs = try e.evalValue(d.rhs);
                if (rhs == .unknown) return e.unknownBinary(node, lhs, rhs);
                if (rhs != .bool) return e.fail(op_token, "'{s}' needs bools, found {s}", .{ e.slice(op_token), rhs.kindName() });
                return rhs;
            },
            else => {},
        }

        const rhs = try e.evalValue(d.rhs);
        if (rhs == .unknown) return e.unknownBinary(node, lhs, rhs);
        switch (op) {
            // Opaque values compare by their value view (pending ones: only
            // known later).
            .equal_equal, .bang_equal, .angle_bracket_left, .angle_bracket_left_equal, .angle_bracket_right, .angle_bracket_right_equal => if (lhs == .@"opaque" or rhs == .@"opaque") {
                const a = try e.plain(lhs, op_token);
                const b = try e.plain(rhs, op_token);
                if (a == .unknown or b == .unknown) return e.unknownBinary(node, a, b);
                return e.binaryOp(op, a, b, op_token);
            },
            else => {},
        }
        return e.binaryOp(op, lhs, rhs, op_token);
    }

    fn binaryOp(e: *Evaluator, op: Token.Tag, lhs: Value, rhs: Value, op_token: TokenIndex) EvalError!Value {
        switch (op) {
            .equal_equal => return .{ .bool = eql(lhs, rhs) },
            .bang_equal => return .{ .bool = !eql(lhs, rhs) },
            .angle_bracket_left, .angle_bracket_left_equal, .angle_bracket_right, .angle_bracket_right_equal => {
                const order = try e.compare(lhs, rhs, op_token);
                return .{ .bool = switch (op) {
                    .angle_bracket_left => order == .lt,
                    .angle_bracket_left_equal => order != .gt,
                    .angle_bracket_right => order == .gt,
                    .angle_bracket_right_equal => order != .lt,
                    else => unreachable,
                } };
            },
            .plus, .minus, .asterisk, .slash, .percent => return e.arithmetic(op, lhs, rhs, op_token),
            else => unreachable,
        }
    }

    fn compare(e: *Evaluator, lhs: Value, rhs_raw: Value, token: TokenIndex) EvalError!std.math.Order {
        const rhs = inUnitOf(lhs, rhs_raw);
        if (asNumber(lhs)) |a| if (asNumber(rhs)) |b| return orderNumbers(a, b);
        if (lhs == .quantity and rhs == .quantity and lhs.quantity.unit == rhs.quantity.unit) {
            return orderNumbers(lhs.quantity.number, rhs.quantity.number);
        }
        return e.fail(token, "cannot compare {s} and {s}", .{ lhs.kindName(), rhs.kindName() });
    }

    fn arithmetic(e: *Evaluator, op: Token.Tag, lhs: Value, rhs_raw: Value, token: TokenIndex) EvalError!Value {
        const rhs = inUnitOf(lhs, rhs_raw);
        if (asNumber(lhs)) |a| if (asNumber(rhs)) |b| return numberValue(try e.numberOp(op, a, b, token));

        // Quantities: same unit for + - and division of two quantities,
        // a plain number for scaling.
        if (lhs == .quantity) {
            const q = lhs.quantity;
            if (rhs == .quantity and rhs.quantity.unit == q.unit) switch (op) {
                .plus, .minus => return .{ .quantity = .{ .number = try e.numberOp(op, q.number, rhs.quantity.number, token), .unit = q.unit } },
                .slash => return numberValue(try e.numberOp(op, q.number, rhs.quantity.number, token)),
                else => {},
            };
            if (asNumber(rhs)) |b| switch (op) {
                .asterisk, .slash => return .{ .quantity = .{ .number = try e.numberOp(op, q.number, b, token), .unit = q.unit } },
                else => {},
            };
        }
        if (rhs == .quantity and op == .asterisk) {
            if (asNumber(lhs)) |a| return .{ .quantity = .{ .number = try e.numberOp(op, a, rhs.quantity.number, token), .unit = rhs.quantity.unit } };
        }
        if (lhs == .quantity and rhs == .quantity) {
            return e.fail(token, "cannot apply '{s}' to quantities in '{s}' and '{s}'", .{ e.slice(token), lhs.quantity.unit.name, rhs.quantity.unit.name });
        }
        return e.fail(token, "cannot apply '{s}' to {s} and {s}", .{ e.slice(token), lhs.kindName(), rhs.kindName() });
    }

    fn numberOp(e: *Evaluator, op: Token.Tag, a: Value.Number, b: Value.Number, token: TokenIndex) EvalError!Value.Number {
        if (a == .int and b == .int) {
            const x = a.int;
            const y = b.int;
            const result = switch (op) {
                .plus => @addWithOverflow(x, y),
                .minus => @subWithOverflow(x, y),
                .asterisk => @mulWithOverflow(x, y),
                .slash, .percent => {
                    if (y == 0) return e.fail(token, "division by zero", .{});
                    if (x == std.math.minInt(i64) and y == -1) return e.fail(token, "integer overflow", .{});
                    return .{ .int = if (op == .slash) @divTrunc(x, y) else @rem(x, y) };
                },
                else => unreachable,
            };
            if (result[1] != 0) return e.fail(token, "integer overflow", .{});
            return .{ .int = result[0] };
        }
        const x = toFloat(a);
        const y = toFloat(b);
        return .{ .float = switch (op) {
            .plus => x + y,
            .minus => x - y,
            .asterisk => x * y,
            .slash => x / y,
            .percent => @rem(x, y),
            else => unreachable,
        } };
    }

    // -- Strings --------------------------------------------------------------

    /// Builds a string from `string` nodes or `multiline_string_line` nodes
    /// (joined with newlines).
    fn evalString(e: *Evaluator, nodes: []const Node.Index) EvalError!Value {
        var text: std.ArrayList(u8) = .empty;
        var is_unknown = false;
        for (nodes, 0..) |node, i| {
            if (i != 0) try text.append(e.arena, '\n');
            for (e.tree.containerItems(node)) |part| {
                switch (e.tag(part)) {
                    .string_text => try decodeEscapes(e.arena, &text, e.slice(e.mainToken(part))),
                    .string_ref => {
                        const value = try e.evalValue(e.data(part).lhs);
                        // Also a pending opaque value (its view isn't known yet).
                        const pending = value == .@"opaque" and if (try e.plainOrNull(value, e.mainToken(part))) |view| view == .unknown else false;
                        if (value == .unknown or pending) {
                            is_unknown = true;
                            continue;
                        }
                        try e.formatInto(&text, value, e.mainToken(part));
                    },
                    else => unreachable,
                }
            }
        }
        if (is_unknown) return .{ .unknown = &.string };
        return .{ .string = text.items };
    }

    fn formatInto(e: *Evaluator, text: *std.ArrayList(u8), value: Value, token: TokenIndex) EvalError!void {
        switch (value) {
            .string => |s| try text.appendSlice(e.arena, s),
            .int, .float, .bool, .enum_literal, .quantity => try text.print(e.arena, "{f}", .{fmtScalar(value)}),
            // Its format, or else its value view.
            .@"opaque" => |o| if (o.info().findCoercion(.to, &.string)) |format| {
                var ctx = e.context();
                const val = format(&ctx, .{ .@"opaque" = o }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CallFailed => return e.fail(token, "{s}", .{ctx.message orelse "formatting failed"}),
                };
                if (val != .string) return e.fail(token, "converting {s} to a string gave {s}", .{ value.kindName(), val.kindName() });
                try text.appendSlice(e.arena, val.string);
            } else try e.formatInto(text, try e.plain(value, token), token),
            else => return e.fail(token, "{s} cannot be used in a string", .{value.kindName()}),
        }
    }
};

fn setParents(tree: *const Ast, parents: []Node.Index, node: Node.Index) void {
    var it = tree.children(node);
    while (it.next()) |child| {
        parents[child] = node;
        setParents(tree, parents, child);
    }
}

/// `Function.call` of lambdas.
fn callClosure(ctx: *value_types.Context, args: []const Value) value_types.Error!Value {
    const closure: *const Closure = @ptrCast(@alignCast(ctx.userdata.?));
    const e = closure.evaluator;
    const errors_before = e.errors.items.len;
    return e.callLambda(closure, args) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.EvalFailed => {
            // Called from this evaluator: the error is already reported.
            if (ctx.evaluator == @as(*anyopaque, e)) {
                ctx.reported = true;
                return error.CallFailed;
            }
            // From another document: pass the message on.
            const message = if (e.errors.items.len > errors_before) e.errors.items[e.errors.items.len - 1].message else "the function failed";
            return ctx.fail("{s}", .{message});
        },
    };
}

/// A value about which nothing is known yet.
const unknown: Value = .{ .unknown = &.any };
const unknown_bool: Value = .{ .unknown = &.bool };

/// `rhs` converted into the unit of `lhs` if both are quantities of the
/// same dimension with factors; otherwise `rhs` unchanged.
fn inUnitOf(lhs: Value, rhs: Value) Value {
    if (lhs != .quantity or rhs != .quantity or lhs.quantity.unit == rhs.quantity.unit) return rhs;
    const converted = value_types.Unit.convert(toFloat(rhs.quantity.number), rhs.quantity.unit, lhs.quantity.unit) orelse return rhs;
    return .{ .quantity = .{ .number = .{ .float = converted }, .unit = lhs.quantity.unit } };
}

/// Formats numbers, bools, enum literals and quantities as text.
pub fn fmtScalar(value: Value) std.fmt.Alt(Value, formatScalar) {
    return .{ .data = value };
}

fn formatScalar(value: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (value) {
        .int => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .enum_literal => |name| try w.writeAll(name),
        .quantity => |q| {
            try formatScalar(numberValue(q.number), w);
            try w.writeAll(q.unit.name);
        },
        else => unreachable,
    }
}

fn decodeEscapes(arena: Allocator, out: *std.ArrayList(u8), raw: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != '\\') {
            try out.append(arena, raw[i]);
            continue;
        }
        // The parser checked every escape.
        i += 1;
        switch (raw[i]) {
            'n' => try out.append(arena, '\n'),
            'r' => try out.append(arena, '\r'),
            't' => try out.append(arena, '\t'),
            'x' => {
                try out.append(arena, std.fmt.parseInt(u8, raw[i + 1 ..][0..2], 16) catch unreachable);
                i += 2;
            },
            'u' => {
                const end = std.mem.indexOfScalarPos(u8, raw, i, '}').?;
                const codepoint = std.fmt.parseInt(u21, raw[i + 2 .. end], 16) catch unreachable;
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(codepoint, &buf) catch unreachable;
                try out.appendSlice(arena, buf[0..len]);
                i = end;
            },
            else => |c| try out.append(arena, c),
        }
    }
}

fn asNumber(value: Value) ?Value.Number {
    return switch (value) {
        .int => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        else => null,
    };
}

fn numberValue(n: Value.Number) Value {
    return switch (n) {
        .int => |i| .{ .int = i },
        .float => |f| .{ .float = f },
    };
}

fn toFloat(n: Value.Number) f64 {
    return switch (n) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
    };
}

fn orderNumbers(a: Value.Number, b: Value.Number) std.math.Order {
    if (a == .int and b == .int) return std.math.order(a.int, b.int);
    return std.math.order(toFloat(a), toFloat(b));
}

/// Deep equality. Integers and floats compare by value.
pub fn eql(a_raw: Value, b_raw: Value) bool {
    const a = a_raw.resolved();
    const b = b_raw.resolved();
    if (asNumber(a)) |x| if (asNumber(b)) |y| return orderNumbers(x, y) == .eq;
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .int, .float => unreachable,
        .null => true,
        .bool => |x| x == b.bool,
        .string => |x| std.mem.eql(u8, x, b.string),
        .enum_literal => |x| std.mem.eql(u8, x, b.enum_literal),
        .quantity => |x| x.unit == b.quantity.unit and orderNumbers(x.number, b.quantity.number) == .eq,
        .list => |x| {
            if (x.len != b.list.len) return false;
            for (x, b.list) |p, q| if (!eql(p, q)) return false;
            return true;
        },
        .object => |x| {
            if (x.len != b.object.len) return false;
            for (x, b.object) |p, q| {
                if (!std.mem.eql(u8, p.name, q.name) or !eql(p.value, q.value)) return false;
            }
            return true;
        },
        .function => |x| x == b.function,
        .unknown => false,
        .type => |x| x == b.type,
        .field_type => |x| x == b.field_type,
        .init_call => |x| {
            if (!std.mem.eql(u8, x.name, b.init_call.name) or x.args.len != b.init_call.args.len) return false;
            for (x.args, b.init_call.args) |p, q| if (!eql(p, q)) return false;
            return true;
        },
        // Compared by their value views before; here only the same value.
        .@"opaque" => |x| x == b.@"opaque",
        .@"union" => |x| std.mem.eql(u8, x.name, b.@"union".name) and eql(x.val.*, b.@"union".val.*),
        .module => |x| x == b.module,
        .unit => |x| x == b.unit,
    };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const stdlib = @import("stdlib.zig");
const convert = @import("convert.zig");

const TestRun = struct {
    arena: std.heap.ArenaAllocator,
    lib: Module,
    tree: Ast,
    result: Result,

    fn deinit(run: *TestRun) void {
        run.lib.deinit(testing.allocator);
        run.arena.deinit();
    }
};

/// Parses, resolves and evaluates `source` with the default std library.
fn testRun(run: *TestRun, source: [:0]const u8) !void {
    run.arena = .init(testing.allocator);
    errdefer run.arena.deinit();
    const arena = run.arena.allocator();
    run.lib = try stdlib.createStdLibrary(testing.allocator);
    errdefer run.lib.deinit(testing.allocator);
    const libraries: []const Module.Named = &.{.{ .name = "std", .module = &run.lib }};

    run.tree = try Ast.parse(arena, source);
    try testing.expectEqual(@as(usize, 0), run.tree.errors.len);
    const sema = try arena.create(Sema);
    sema.* = try Sema.analyze(arena, &run.tree, .{ .libraries = libraries });
    try testing.expectEqual(@as(usize, 0), sema.errors.len);
    run.result = try evaluate(arena, &run.tree, sema, .{ .libraries = libraries });
}

/// Compares the evaluated document, written as single-line JSON.
fn testEval(source: [:0]const u8, expected_json: []const u8) !void {
    var run: TestRun = undefined;
    try testRun(&run, source);
    defer run.deinit();
    for (run.result.errors) |err| std.debug.print("unexpected error: {s}\n", .{err.message});
    try testing.expectEqual(@as(usize, 0), run.result.errors.len);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var report: convert.Report = .{ .arena = run.arena.allocator() };
    try convert.write(.json, run.result.value, &out.writer, &report);
    // Compare without layout.
    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(testing.allocator);
    var in_string = false;
    for (out.written(), 0..) |c, i| {
        if (c == '"' and (i == 0 or out.written()[i - 1] != '\\')) in_string = !in_string;
        if (!in_string and (c == ' ' or c == '\n')) continue;
        try compact.append(testing.allocator, c);
    }
    try testing.expectEqualStrings(expected_json, compact.items);
}

fn testEvalError(source: [:0]const u8, expected_message: []const u8) !void {
    var run: TestRun = undefined;
    try testRun(&run, source);
    defer run.deinit();
    try testing.expectEqual(@as(usize, 1), run.result.errors.len);
    try testing.expectEqualStrings(expected_message, run.result.errors[0].message);
}

test "literals and arithmetic" {
    try testEval("a: 1 + 2 * 3, b: 7 / 2, c: 7.0 / 2, d: -7 % 3, e: 0x10 + 1_000, f: 1e3",
        \\{"a":7,"b":3,"c":3.5,"d":-1,"e":1016,"f":1000.0}
    );
    try testEval("a: 1 < 2, b: 2.5 >= 3, c: 1 == 1.0, d: [1, \"x\"] == [1, \"x\"], e: .linux != .windows",
        \\{"a":true,"b":false,"c":true,"d":true,"e":true}
    );
    try testEvalError("a: 9223372036854775807 + 1", "integer overflow");
    try testEvalError("a: 1 / 0", "division by zero");
    try testEvalError("a: 1 + \"x\"", "cannot apply '+' to an integer and a string");
    try testEvalError("a: 99999999999999999999", "integer '99999999999999999999' does not fit into 64 bits");
}

test "quantities" {
    try testEval("use std, use pt: std.units.pt, a: 2 * 3pt + 1pt, b: 12pt / 4pt, c: -2pt, d: 3pt > 2pt",
        \\{"a":{"value":7,"unit":"pt"},"b":3,"c":{"value":-2,"unit":"pt"},"d":true}
    );
    // Units of the same dimension convert by their factor.
    try testEval("use std, use pt: std.units.pt, use inch: std.units.in, a: 1inch > 71pt, b: 1inch < 73pt",
        \\{"a":true,"b":true}
    );
}

test "references and laziness" {
    // Forward references, paths through aliases, private `use` objects.
    try testEval("a: b.c, b: d, d{ c: 1 }, use u{ x: 2 }, e: u.x",
        \\{"a":1,"b":{"c":1},"d":{"c":1},"e":2}
    );
    try testEvalError("a: b, b: a", "'a' depends on itself");
    try testEvalError("use x: x", "'x' depends on itself");
    // Errors in unused bindings are still reported.
    try testEvalError("use x: 1 + true, a: 1", "cannot apply '+' to an integer and a bool");
}

test "strings" {
    try testEval(
        \\meta{ name: "sdn", version: 3 }
        \\a: "$meta.name-$meta.version, \$5 \u{e4}\x41\n$meta.name#.x"
        \\b:
        \\  \\line $meta.name
        \\  \\"two"
        \\c:
        \\  #\\raw $x \n
        \\  #\\
    ,
        \\{"meta":{"name":"sdn","version":3},"a":"sdn-3, $5 äA\nsdn.x","b":"line sdn\n\"two\"","c":"raw $x \\n\n"}
    );
    try testEvalError("o{}, a: \"$o\"", "an object cannot be used in a string");
}

test "control flow" {
    try testEval(
        \\a: if (1 < 2) "yes" else "no"
        \\b: switch (.b) { .a => 1, .b, .c => 2, else => 3 }
        \\c: switch (5) { 1 => 1, else => 0 }
        \\d: null orelse 4
        \\e: false and (1 / 0 == 0)
        \\f: [10, 20, 30][1]
    ,
        \\{"a":"yes","b":2,"c":0,"d":4,"e":false,"f":20}
    );
    try testEvalError("a: switch (1) { 2 => 0 }", "no switch prong matches");
    try testEvalError("a: if (1) 2 else 3", "'if' needs a bool, found an integer");
    try testEvalError("a: [1][1]", "index 1 is out of bounds for a list of length 1");
}

test "calls" {
    try testEval("use std, a: std.math.pow(2, 10), c: std.math.max(1, 2.5)",
        \\{"a":1024,"c":2.5}
    );
    try testEvalError("use std, a: std.math.pow(2)", "expected 2 argument(s), found 1");
    try testEvalError("a: 1(2)", "cannot call an integer");
}

test "raw identifiers" {
    try testEval(
        \\@"content-type": "text"
        \\@"if": 1
        \\a: @"if" + 1
        \\b: "$@"content-type"!"
        \\c: .@"x y"
        \\o{ @"a b": 2 }
        \\d: o.@"a b"
    ,
        \\{"content-type":"text","if":1,"a":2,"b":"text!","c":"x y","o":{"a b":2},"d":2}
    );
}

const TestPath = @import("test_types.zig").Path;

test "opaque types" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var host = try TestPath.module(gpa);
    defer host.deinit(gpa);
    const libraries: []const Module.Named = &.{.{ .name = "host", .module = &host }};

    var tree = try Ast.parse(a,
        \\use host
        \\// `.file(...)` meets its type at the parameter.
        \\a: host.open(.file("x/a.txt"))
        \\use p: host.Path.file("x/a.txt")
        \\// Fields come from the value view, methods from the type.
        \\b: p.name
        \\c: "$p"
        \\d: p.join("b").dir
        \\e: p == host.Path.file("x/a.txt")
        \\f: p
        \\g: [host.Path.file("z/b"), host.Path.file("y/a")].sortBy([q] => q.name).map([q] => "$q")
        \\use u: host.later()
        \\h: u.name
        \\i: u.join("c")
    );
    const sema = try Sema.analyze(a, &tree, .{ .libraries = libraries });
    try testing.expectEqual(@as(usize, 0), sema.errors.len);
    const result = try evaluate(a, &tree, &sema, .{ .libraries = libraries });
    for (result.errors) |err| std.debug.print("{s}\n", .{err.message});
    try testing.expectEqual(@as(usize, 0), result.errors.len);

    const fields = result.value.object;
    // Only known at run time, but typed: a string field of the view, and a
    // Path from the method.
    try testing.expect(fields[7].value.unknown.kind == .string);
    try testing.expect(fields[8].value.unknown == &TestPath.path_type);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var report: convert.Report = .{ .arena = a };
    try convert.write(.json, .{ .object = fields[0..7] }, &out.writer, &report);
    try testing.expectEqualStrings(
        \\{
        \\  "a": "x/a.txt",
        \\  "b": "a.txt",
        \\  "c": "x/a.txt",
        \\  "d": "x/a.txt",
        \\  "e": true,
        \\  "f": {
        \\    "dir": "x",
        \\    "name": "a.txt"
        \\  },
        \\  "g": [
        \\    "y/a",
        \\    "z/b"
        \\  ]
        \\}
        \\
    , out.written());

    // Errors: no such init, a method that doesn't exist, no format needed.
    var bad_tree = try Ast.parse(a, "use host\na: host.open(.dir(\"x\"))\nb: host.Path.file(\"a\").nope");
    const bad_sema = try Sema.analyze(a, &bad_tree, .{ .libraries = libraries });
    const bad = try evaluate(a, &bad_tree, &bad_sema, .{ .libraries = libraries });
    try testing.expectEqual(@as(usize, 2), bad.errors.len);
    try testing.expectEqualStrings("Path has no init 'dir'", bad.errors[0].message);
    try testing.expectEqualStrings("no field or member named 'nope'", bad.errors[1].message);
}

test "libraries with their own value" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var host: Module = .{};
    defer host.deinit(gpa);
    const os = try host.addModule(gpa, "os", "");
    os.value = .{ .string = "linux" };
    try os.put(gpa, "theme", .{ .string = "dark" }, "");
    const cfg = try host.addModule(gpa, "cfg", "");
    cfg.value = .{ .object = &.{.{ .name = "x", .value = .{ .int = 1 } }} };
    const libraries: []const Module.Named = &.{.{ .name = "host", .module = &host }};

    var tree = try Ast.parse(arena.allocator(),
        \\use host
        \\a: host.os
        \\b: host.os.theme
        \\c: "$host.os"
        \\d: host.os == "linux"
        \\e: host.cfg.x
    );
    const sema = try Sema.analyze(arena.allocator(), &tree, .{ .libraries = libraries });
    try testing.expectEqual(@as(usize, 0), sema.errors.len);
    const result = try evaluate(arena.allocator(), &tree, &sema, .{ .libraries = libraries });
    try testing.expectEqual(@as(usize, 0), result.errors.len);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var report: convert.Report = .{ .arena = arena.allocator() };
    try convert.write(.json, result.value, &out.writer, &report);
    try testing.expectEqualStrings(
        \\{
        \\  "a": "linux",
        \\  "b": "dark",
        \\  "c": "linux",
        \\  "d": true,
        \\  "e": 1
        \\}
        \\
    , out.written());
}

test "functions that return nothing" {
    try testEval("use std.library{}, a: 1",
        \\{"a":1}
    );
    try testEvalError("use std, a: std.library{}", "'library' returns nothing, it can only be used as `use std.library...`");
    // Only the call itself is allowed in the directive, not a call in its arguments.
    try testEvalError("use std\nuse std.library{ x: std.schema(.file(\"s.sdn\")) }", "'schema' returns nothing, it can only be used as `use std.schema...`");
}

test "lambdas" {
    // The example from the design.
    try testEval(
        \\use global{ offset: 1 }
        \\use list: [1, 2, 3, 4]
        \\result: list.map([x] => x + global.offset)
    ,
        \\{"result":[2,3,4,5]}
    );
    try testEval(
        \\use add: [x, y] => x + y
        \\use rev: args => args.reverse()
        \\use adder: [x] => [y] => x + y
        \\use answer: [] => 42
        \\a: add(1, 2)
        \\b: rev(1, 2, 3)
        \\c: adder(1)(2)
        \\d: answer()
        \\e: [1, 2, 3].map([x] => "n$x")
    ,
        \\{"a":3,"b":[3,2,1],"c":3,"d":42,"e":["n1","n2","n3"]}
    );
    try testEvalError("use add: [x, y] => x + y, a: add(1)", "expected 2 argument(s), found 1");
    try testEvalError("use f: [n] => f(n), a: f(1)", "functions call each other too deeply (more than 256 levels)");
    // An error in the body is reported once, where it happens.
    try testEvalError("use f: [x] => x + \"a\", a: [1].map(f)", "cannot apply '+' to an integer and a string");
    // A lambda is a function value: JSON leaves it out.
    try testEval("use std, f: [x] => x, a: std.math.max(1, 2)",
        \\{"a":2}
    );
}

test "methods" {
    try testEval(
        \\use people: [{ name: "bo", age: 3 }, { name: "al", age: 1 }, { name: "cy", age: 3 }]
        \\sorted: people.sortBy([p] => p.age).map([p] => p.name)
        \\adults: people.filter([p] => p.age > 2).len()
        \\al: people.find([p] => p.name == "al").age
        \\some: people.any([p] => p.age == 1)
        \\every: people.all([p] => p.age == 1)
        \\numbers: [3, 1, 2].sort()
        \\words: "a,b,c".split(",").reverse().join("-")
        \\shout: "hi".upper()
        \\ends: [[1, 2].first(), [1, 2].last(), [].first()]
        \\keys: { x: 1, y: 2 }.keys()
        \\pairs: { x: 1 }.fields()
    ,
        \\{"sorted":["al","bo","cy"],"adults":2,"al":1,"some":true,"every":false,"numbers":[1,2,3],"words":"c-b-a","shout":"HI","ends":[1,2,null],"keys":["x","y"],"pairs":[{"name":"x","value":1}]}
    );
    try testEvalError("a: [1, \"x\"].sort()", "cannot sort an integer and a string");
    try testEvalError("a: [1].filter([x] => x)", "the function must return a bool, found an integer");
    // A field wins over a method of the same name.
    try testEval("o{ keys: 1 }, a: o.keys",
        \\{"o":{"keys":1},"a":1}
    );
}

test "list documents" {
    try testEval("[ { use x: 1, y: x }, 2 ]",
        \\[{"y":1},2]
    );
}
