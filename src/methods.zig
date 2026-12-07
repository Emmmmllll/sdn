//! Methods of lists, strings and objects: `xs.map([x] => x * 2)`,
//! `name.upper()`, `config.keys()`. A field of an object wins over a method
//! of the same name.

const std = @import("std");
const Allocator = std.mem.Allocator;
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Type = value_types.Type;
const Function = value_types.Function;
const Context = value_types.Context;
const Error = value_types.Error;

pub const Receiver = enum { list, string, object };

pub const Method = struct {
    name: []const u8,
    doc: []const u8,
    params: []const *const Type,
    returns: *const Type,
    call: *const fn (ctx: *Context, receiver: Value, args: []const Value) Error!Value,
};

pub fn receiverOf(value: Value) ?Receiver {
    return switch (value) {
        .list => .list,
        .string => .string,
        .object => .object,
        else => null,
    };
}

pub fn all(receiver: Receiver) []const Method {
    return switch (receiver) {
        .list => &list_methods,
        .string => &string_methods,
        .object => &object_methods,
    };
}

pub fn find(receiver: Receiver, name: []const u8) ?*const Method {
    for (all(receiver)) |*method| if (std.mem.eql(u8, method.name, name)) return method;
    return null;
}

/// The method as a function value with its receiver bound.
pub fn bind(arena: Allocator, method: *const Method, receiver: Value) Allocator.Error!Value {
    const bound = try arena.create(Bound);
    bound.* = .{ .method = method, .receiver = receiver };
    const function = try arena.create(Function);
    function.* = .{
        .call = callBound,
        .userdata = bound,
        .params = method.params,
        .returns = method.returns,
        .doc = method.doc,
    };
    return .{ .function = function };
}

/// A method of an opaque type with its receiver bound: `p.join("x")` calls
/// `join(p, "x")`.
pub fn bindFirst(arena: Allocator, function: *const Function, receiver: Value) Allocator.Error!Value {
    const bound = try arena.create(BoundFirst);
    bound.* = .{ .function = function, .receiver = receiver };
    const result = try arena.create(Function);
    result.* = .{
        .call = callBoundFirst,
        .userdata = bound,
        .params = if (function.params) |params| (if (params.len > 0) params[1..] else params) else null,
        .rest = function.rest,
        .returns = function.returns,
        .doc = function.doc,
        .accepts_unknown = function.accepts_unknown,
    };
    return .{ .function = result };
}

const BoundFirst = struct {
    function: *const Function,
    receiver: Value,
};

fn callBoundFirst(ctx: *Context, args: []const Value) Error!Value {
    const bound: *const BoundFirst = @ptrCast(@alignCast(ctx.userdata.?));
    const with_receiver = try ctx.arena.alloc(Value, args.len + 1);
    with_receiver[0] = bound.receiver;
    @memcpy(with_receiver[1..], args);
    return ctx.callFunction(bound.function, with_receiver);
}

const Bound = struct {
    method: *const Method,
    receiver: Value,
};

fn callBound(ctx: *Context, args: []const Value) Error!Value {
    const bound: *const Bound = @ptrCast(@alignCast(ctx.userdata.?));
    if (args.len != bound.method.params.len) {
        return ctx.fail("'{s}' expects {d} argument(s), found {d}", .{ bound.method.name, bound.method.params.len, args.len });
    }
    return bound.method.call(ctx, bound.receiver, args);
}

// ---------------------------------------------------------------------------
// Signatures

const any: Type = .{ .kind = .any };
const boolean: Type = .{ .kind = .bool };
const int: Type = .{ .kind = .{ .int = .{} } };
const string: Type = .{ .kind = .string };
const list: Type = .{ .kind = .{ .list = &any } };
const string_list: Type = .{ .kind = .{ .list = &string } };
const optional_any: Type = .{ .kind = .{ .optional = &any } };
/// `[x] => ...`
const callback: Type = .{ .name = "a function [item] => ...", .kind = .{ .function = .{ .params = &.{&any}, .returns = &any } } };
/// `[x] => ...` returning a bool
const predicate: Type = .{ .name = "a function [item] => bool", .kind = .{ .function = .{ .params = &.{&any}, .returns = &boolean } } };

const list_methods = [_]Method{
    .{ .name = "map", .doc = "`map(f)`: a list of `f(item)` for each item.", .params = &.{&callback}, .returns = &list, .call = map },
    .{ .name = "filter", .doc = "`filter(f)`: the items for which `f(item)` is true.", .params = &.{&predicate}, .returns = &list, .call = filter },
    .{ .name = "find", .doc = "`find(f)`: the first item for which `f(item)` is true, or null.", .params = &.{&predicate}, .returns = &optional_any, .call = findItem },
    .{ .name = "any", .doc = "`any(f)`: whether `f(item)` is true for some item.", .params = &.{&predicate}, .returns = &boolean, .call = anyItem },
    .{ .name = "all", .doc = "`all(f)`: whether `f(item)` is true for every item.", .params = &.{&predicate}, .returns = &boolean, .call = allItems },
    .{ .name = "sort", .doc = "`sort()`: the items sorted (numbers, strings, bools or quantities).", .params = &.{}, .returns = &list, .call = sort },
    .{ .name = "sortBy", .doc = "`sortBy(f)`: the items sorted by `f(item)`, e.g. `people.sortBy([p] => p.age)`. Items with equal keys keep their order.", .params = &.{&callback}, .returns = &list, .call = sortBy },
    .{ .name = "reverse", .doc = "`reverse()`: the items in reverse order.", .params = &.{}, .returns = &list, .call = reverse },
    .{ .name = "len", .doc = "`len()`: the number of items.", .params = &.{}, .returns = &int, .call = listLen },
    .{ .name = "first", .doc = "`first()`: the first item, or null.", .params = &.{}, .returns = &optional_any, .call = first },
    .{ .name = "last", .doc = "`last()`: the last item, or null.", .params = &.{}, .returns = &optional_any, .call = last },
    .{ .name = "join", .doc = "`join(sep)`: the strings joined with `sep` between them.", .params = &.{&string}, .returns = &string, .call = join },
};

const string_methods = [_]Method{
    .{ .name = "len", .doc = "`len()`: the number of characters (Unicode code points).", .params = &.{}, .returns = &int, .call = stringLen },
    .{ .name = "upper", .doc = "`upper()`: in upper case (ASCII letters).", .params = &.{}, .returns = &string, .call = upper },
    .{ .name = "lower", .doc = "`lower()`: in lower case (ASCII letters).", .params = &.{}, .returns = &string, .call = lower },
    .{ .name = "split", .doc = "`split(sep)`: the parts between occurrences of `sep`.", .params = &.{&string}, .returns = &string_list, .call = split },
};

const object_methods = [_]Method{
    .{ .name = "keys", .doc = "`keys()`: the field names.", .params = &.{}, .returns = &string_list, .call = keys },
    .{ .name = "values", .doc = "`values()`: the field values.", .params = &.{}, .returns = &list, .call = values },
    .{ .name = "fields", .doc = "`fields()`: the fields as a list of `{ name, value }`.", .params = &.{}, .returns = &list, .call = fields },
};

// ---------------------------------------------------------------------------
// Lists

fn functionArg(ctx: *Context, value: Value) Error!*const Function {
    const v = value.resolved();
    if (v != .function) return ctx.fail("expected a function like [x] => ..., found {s}", .{v.kindName()});
    return v.function;
}

fn callOne(ctx: *Context, f: *const Function, item: Value) Error!Value {
    return ctx.callFunction(f, &.{item});
}

fn callBool(ctx: *Context, f: *const Function, item: Value) Error!?bool {
    const result = (try callOne(ctx, f, item)).resolved();
    return switch (result) {
        .bool => |b| b,
        // Only known when the program runs.
        .unknown => null,
        else => ctx.fail("the function must return a bool, found {s}", .{result.kindName()}),
    };
}

const unknown: Value = .{ .unknown = &any };

fn map(ctx: *Context, receiver: Value, args: []const Value) Error!Value {
    const f = try functionArg(ctx, args[0]);
    const items = try ctx.arena.alloc(Value, receiver.list.len);
    for (receiver.list, items) |item, *out| out.* = try callOne(ctx, f, item);
    return .{ .list = items };
}

fn filter(ctx: *Context, receiver: Value, args: []const Value) Error!Value {
    const f = try functionArg(ctx, args[0]);
    var kept: std.ArrayList(Value) = .empty;
    for (receiver.list) |item| {
        const keep = try callBool(ctx, f, item) orelse return unknown;
        if (keep) try kept.append(ctx.arena, item);
    }
    return .{ .list = kept.items };
}

fn findItem(ctx: *Context, receiver: Value, args: []const Value) Error!Value {
    const f = try functionArg(ctx, args[0]);
    for (receiver.list) |item| {
        if (try callBool(ctx, f, item) orelse return unknown) return item;
    }
    return .null;
}

fn anyItem(ctx: *Context, receiver: Value, args: []const Value) Error!Value {
    const f = try functionArg(ctx, args[0]);
    for (receiver.list) |item| {
        if (try callBool(ctx, f, item) orelse return unknown) return .{ .bool = true };
    }
    return .{ .bool = false };
}

fn allItems(ctx: *Context, receiver: Value, args: []const Value) Error!Value {
    const f = try functionArg(ctx, args[0]);
    for (receiver.list) |item| {
        if (!(try callBool(ctx, f, item) orelse return unknown)) return .{ .bool = false };
    }
    return .{ .bool = true };
}

/// The order of two sort keys of the same kind.
fn order(a: Value, b: Value) std.math.Order {
    return switch (a) {
        .int, .float => std.math.order(toFloat(a), toFloat(b)),
        .string => |s| std.mem.order(u8, s, b.string),
        .bool => |x| std.math.order(@intFromBool(x), @intFromBool(b.bool)),
        .quantity => std.math.order(numberOf(a.quantity.number), value_types.Unit.convert(numberOf(b.quantity.number), b.quantity.unit, a.quantity.unit).?),
        else => unreachable,
    };
}

fn toFloat(v: Value) f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        else => unreachable,
    };
}

fn numberOf(n: Value.Number) f64 {
    return switch (n) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
    };
}

/// Checks that all keys can be compared with each other.
fn checkKeys(ctx: *Context, sort_keys: []const Value) Error!void {
    if (sort_keys.len == 0) return;
    const first_key = sort_keys[0];
    for (sort_keys) |key| {
        const ok = switch (first_key) {
            .int, .float => key == .int or key == .float,
            .string => key == .string,
            .bool => key == .bool,
            .quantity => key == .quantity and value_types.Unit.convert(1, key.quantity.unit, first_key.quantity.unit) != null,
            else => false,
        };
        if (!ok) return ctx.fail("cannot sort {s} and {s}", .{ first_key.kindName(), key.kindName() });
    }
}

/// A stable sort of `items` by `sort_keys`.
fn sortWithKeys(ctx: *Context, items: []const Value, sort_keys: []const Value) Error!Value {
    try checkKeys(ctx, sort_keys);
    const indices = try ctx.arena.alloc(usize, items.len);
    for (indices, 0..) |*i, n| i.* = n;
    std.sort.block(usize, indices, sort_keys, struct {
        fn lessThan(k: []const Value, a: usize, b: usize) bool {
            return order(k[a], k[b]) == .lt;
        }
    }.lessThan);
    const sorted = try ctx.arena.alloc(Value, items.len);
    for (indices, sorted) |i, *out| out.* = items[i];
    return .{ .list = sorted };
}

fn sort(ctx: *Context, receiver: Value, _: []const Value) Error!Value {
    const sort_keys = try ctx.arena.alloc(Value, receiver.list.len);
    for (receiver.list, sort_keys) |item, *key| {
        key.* = item.resolved();
        if (key.* == .unknown) return unknown;
    }
    return sortWithKeys(ctx, receiver.list, sort_keys);
}

fn sortBy(ctx: *Context, receiver: Value, args: []const Value) Error!Value {
    const f = try functionArg(ctx, args[0]);
    const sort_keys = try ctx.arena.alloc(Value, receiver.list.len);
    for (receiver.list, sort_keys) |item, *key| {
        key.* = (try callOne(ctx, f, item)).resolved();
        if (key.* == .unknown) return unknown;
    }
    return sortWithKeys(ctx, receiver.list, sort_keys);
}

fn reverse(ctx: *Context, receiver: Value, _: []const Value) Error!Value {
    const items = try ctx.arena.dupe(Value, receiver.list);
    std.mem.reverse(Value, items);
    return .{ .list = items };
}

fn listLen(_: *Context, receiver: Value, _: []const Value) Error!Value {
    return .{ .int = @intCast(receiver.list.len) };
}

fn first(_: *Context, receiver: Value, _: []const Value) Error!Value {
    return if (receiver.list.len == 0) .null else receiver.list[0];
}

fn last(_: *Context, receiver: Value, _: []const Value) Error!Value {
    return if (receiver.list.len == 0) .null else receiver.list[receiver.list.len - 1];
}

fn join(ctx: *Context, receiver: Value, args: []const Value) Error!Value {
    const sep = try ctx.expectString(args[0]);
    var out: std.ArrayList(u8) = .empty;
    for (receiver.list, 0..) |item, i| {
        const v = item.resolved();
        if (v == .unknown) return .{ .unknown = &string };
        if (i != 0) try out.appendSlice(ctx.arena, sep);
        try out.appendSlice(ctx.arena, try ctx.expectString(v));
    }
    return .{ .string = out.items };
}

// ---------------------------------------------------------------------------
// Strings

fn stringLen(_: *Context, receiver: Value, _: []const Value) Error!Value {
    const count = std.unicode.utf8CountCodepoints(receiver.string) catch receiver.string.len;
    return .{ .int = @intCast(count) };
}

fn upper(ctx: *Context, receiver: Value, _: []const Value) Error!Value {
    return .{ .string = try std.ascii.allocUpperString(ctx.arena, receiver.string) };
}

fn lower(ctx: *Context, receiver: Value, _: []const Value) Error!Value {
    return .{ .string = try std.ascii.allocLowerString(ctx.arena, receiver.string) };
}

fn split(ctx: *Context, receiver: Value, args: []const Value) Error!Value {
    const sep = try ctx.expectString(args[0]);
    if (sep.len == 0) return ctx.fail("the separator can't be empty", .{});
    var parts: std.ArrayList(Value) = .empty;
    var it = std.mem.splitSequence(u8, receiver.string, sep);
    while (it.next()) |part| try parts.append(ctx.arena, .{ .string = part });
    return .{ .list = parts.items };
}

// ---------------------------------------------------------------------------
// Objects

fn keys(ctx: *Context, receiver: Value, _: []const Value) Error!Value {
    const items = try ctx.arena.alloc(Value, receiver.object.len);
    for (receiver.object, items) |f, *out| out.* = .{ .string = f.name };
    return .{ .list = items };
}

fn values(ctx: *Context, receiver: Value, _: []const Value) Error!Value {
    const items = try ctx.arena.alloc(Value, receiver.object.len);
    for (receiver.object, items) |f, *out| out.* = f.value;
    return .{ .list = items };
}

fn fields(ctx: *Context, receiver: Value, _: []const Value) Error!Value {
    const items = try ctx.arena.alloc(Value, receiver.object.len);
    for (receiver.object, items) |f, *out| {
        const pair = try ctx.arena.alloc(Value.Field, 2);
        pair[0] = .{ .name = "name", .value = .{ .string = f.name } };
        pair[1] = .{ .name = "value", .value = f.value };
        out.* = .{ .object = pair };
    }
    return .{ .list = items };
}
