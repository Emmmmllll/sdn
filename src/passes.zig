//! Reading a document in passes, for runners whose documents depend on
//! work done between the passes (fetching dependencies, building).
//!
//! The document is parsed once. Each pass evaluates it with the libraries
//! of that pass, keeping what earlier passes already know completely (see
//! `Document.evaluate`). Functions a pass can't run yet return values that are only known later:
//! `.unknown` values, or opaque values whose value view is `.unknown`
//! ("pending" values, e.g. a dependency that is described but not fetched).
//! Everything that depends on them is only known later too, but still type
//! checked. The runner reads what is known and does its work:
//!
//!     var doc = try sdn.passes.Document.init(gpa, source, .{ .schema = sdn.schemaOf(Package) });
//!     defer doc.deinit();
//!
//!     // `pkg` lives as long as `doc`; its userdata says what is fetched.
//!     var first = try doc.evaluate(&.{.{ .name = "pkg", .module = &pkg }});
//!     defer first.deinit();
//!     const meta = try first.get(Meta, "meta", &diagnostics); // error.NotKnownYet if it depends on later passes
//!     const deps = first.value("deps").?;                    // pending values: what to fetch
//!
//!     state.fetched = true;
//!     var second = try doc.evaluate(&.{.{ .name = "pkg", .module = &pkg }});
//!     defer second.deinit();
//!     const build = try second.get([]const u8, "build", &diagnostics);

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = @import("Ast.zig");
const Module = @import("Module.zig");
const analysis = @import("analysis.zig");
const Eval = @import("Eval.zig");
const stdlib = @import("stdlib.zig");
const typed = @import("typed.zig");
const value_types = @import("Value.zig");
const Value = value_types.Value;
const Type = value_types.Type;

pub const Options = struct {
    /// The schema the document is checked against in every pass. The
    /// document's own `std.schema` has no effect then.
    schema: ?*const Type = null,
    /// Provide the default `std` library (unless a pass gives one).
    add_std: bool = true,
    /// Reads files the document names in `std.library`. Without it, such
    /// documents fail.
    files: ?analysis.Files = null,
    /// The document's directory, for the paths in `std.library`.
    base_dir: []const u8 = ".",
};

pub const Document = struct {
    gpa: Allocator,
    source: [:0]const u8,
    options: Options,
    std_lib: ?*Module,
    /// The tree, the names and the values kept across passes.
    session: *std.heap.ArenaAllocator,
    tree: *const Ast,
    resolved: ?Resolved = null,

    /// What stays valid while the libraries keep their names.
    const Resolved = struct {
        libraries: []const Module.Named,
        /// Steps 1 and 2 (configuration, names).
        analysis: analysis.Analysis,
        /// Null if the document has syntax errors.
        state: ?Eval.State,
    };

    /// Keeps a copy of `source` and parses it.
    pub fn init(gpa: Allocator, source: []const u8, options: Options) Allocator.Error!Document {
        const copy = try gpa.dupeSentinel(u8, source, 0);
        errdefer gpa.free(copy);
        const session = try gpa.create(std.heap.ArenaAllocator);
        session.* = .init(gpa);
        errdefer {
            session.deinit();
            gpa.destroy(session);
        }
        const tree = try session.allocator().create(Ast);
        tree.* = try Ast.parse(session.allocator(), copy);
        var std_lib: ?*Module = null;
        if (options.add_std) {
            const lib = try gpa.create(Module);
            errdefer gpa.destroy(lib);
            lib.* = try stdlib.createStdLibrary(gpa);
            std_lib = lib;
        }
        return .{ .gpa = gpa, .source = copy, .options = options, .std_lib = std_lib, .session = session, .tree = tree };
    }

    pub fn deinit(doc: *Document) void {
        if (doc.std_lib) |lib| {
            lib.deinit(doc.gpa);
            doc.gpa.destroy(lib);
        }
        doc.session.deinit();
        doc.gpa.destroy(doc.session);
        doc.gpa.free(doc.source);
    }

    /// Forgets the names and the kept values: the next pass resolves and
    /// evaluates the whole document again. Needed when a library is
    /// replaced by another object under the same name.
    pub fn reset(doc: *Document) void {
        doc.resolved = null;
    }

    /// Evaluates the document with the libraries of one pass.
    ///
    /// The document is parsed once. Names are resolved again only when the
    /// libraries change (their names or `Module` pointers); otherwise the
    /// values that are completely known stay from earlier passes, and only
    /// the rest is evaluated again (pending values, failed fields, values
    /// made from pending ones). So libraries must outlive the document and
    /// keep their state in their userdata, which a runner changes between
    /// passes; call `reset` when a library object is replaced.
    ///
    /// A `Pass` stays valid until the document is freed.
    pub fn evaluate(doc: *Document, libraries: []const Module.Named) Allocator.Error!Pass {
        const arena = try doc.gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(doc.gpa);
        errdefer {
            arena.deinit();
            doc.gpa.destroy(arena);
        }
        const a = arena.allocator();
        var all: std.ArrayList(Module.Named) = .empty;
        try all.appendSlice(a, libraries);
        if (doc.std_lib) |lib| try all.append(a, .{ .name = "std", .module = lib });

        if (doc.resolved == null or !sameLibraries(doc.resolved.?.libraries, all.items)) {
            doc.resolved = null;
            const s = doc.session.allocator();
            const kept = try s.dupe(Module.Named, all.items);
            for (kept) |*lib| lib.name = try s.dupe(u8, lib.name);
            const resolved = try analysis.resolve(s, doc.tree, .{
                .libraries = kept,
                .schema = doc.options.schema,
                .files = doc.options.files,
                .base_dir = doc.options.base_dir,
            });
            const state: ?Eval.State = if (doc.tree.errors.len != 0) null else try .init(s, doc.tree, resolved.sema, .{
                .libraries = resolved.libraries,
                .expected = resolved.schema,
            });
            doc.resolved = .{ .libraries = kept, .analysis = resolved, .state = state };
        }

        const resolved = &doc.resolved.?;
        var result = resolved.analysis;
        if (resolved.state) |state| try analysis.checkResult(a, &result, try state.evaluate());
        return .{ .gpa = doc.gpa, .arena = arena, .analysis = result };
    }

    /// How many `field` and `use` values the next pass keeps (for tests
    /// and statistics).
    pub fn keptValues(doc: *const Document) usize {
        const resolved = doc.resolved orelse return 0;
        const state = resolved.state orelse return 0;
        return state.kept();
    }

    fn sameLibraries(a: []const Module.Named, b: []const Module.Named) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (!std.mem.eql(u8, x.name, y.name) or x.module != y.module) return false;
        }
        return true;
    }
};

/// One evaluation of the document. Values live until `deinit`.
pub const Pass = struct {
    gpa: Allocator,
    arena: *std.heap.ArenaAllocator,
    analysis: analysis.Analysis,

    pub fn deinit(pass: *Pass) void {
        pass.arena.deinit();
        pass.gpa.destroy(pass.arena);
    }

    /// Whether the document is free of problems in this pass (values only
    /// known later are fine).
    pub fn ok(pass: *const Pass) bool {
        return !pass.analysis.hasErrors();
    }

    /// Adds the problems of this pass to `d`.
    pub fn report(pass: *const Pass, d: *typed.Diagnostics) Allocator.Error!void {
        try typed.reportAnalysis(d, pass.arena.allocator(), pass.analysis);
    }

    /// The value at the dotted `path` ("" for the document), after the
    /// schema check (defaults filled in). Null if it isn't there or the pass
    /// failed.
    pub fn value(pass: *const Pass, path: []const u8) ?Value {
        if (!pass.ok()) return null;
        var v = pass.analysis.checked orelse return null;
        if (path.len == 0) return v;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |name| {
            const fields = switch (v.resolved()) {
                .object => |fields| fields,
                // `backend.file` of `.file("x")`: the payload, if set.
                .@"union" => |u| {
                    if (!std.mem.eql(u8, u.name, name)) return null;
                    v = u.val.*;
                    continue;
                },
                else => return null,
            };
            v = for (fields) |f| {
                if (std.mem.eql(u8, f.name, name)) break f.value;
            } else return null;
        }
        return v;
    }

    /// Whether the value at `path` is there and completely known.
    pub fn isKnown(pass: *const Pass, path: []const u8) Allocator.Error!bool {
        const v = pass.value(path) orelse return false;
        var segments: std.ArrayList(Ast.PathSegment) = .empty;
        return (try pass.firstUnknown(v, &segments)) == false;
    }

    pub const GetError = typed.Error || error{ NotKnownYet, NotFound };

    /// Converts the value at `path` into `T` (see `sdn.eval`). Fails with
    /// `error.NotKnownYet` if a part of it is only known in a later pass;
    /// `diagnostics` then names that part.
    pub fn get(pass: *const Pass, comptime T: type, path: []const u8, diagnostics: ?*typed.Diagnostics) GetError!T {
        const a = pass.arena.allocator();
        const tree = pass.analysis.tree;
        if (!pass.ok()) {
            if (diagnostics) |d| try pass.report(d);
            return error.InvalidDocument;
        }
        const v = pass.value(path) orelse {
            if (diagnostics) |d| try d.add(tree, null, "'{s}' is missing", .{path});
            return error.NotFound;
        };
        var segments: std.ArrayList(Ast.PathSegment) = .empty;
        if (path.len != 0) {
            var it = std.mem.splitScalar(u8, path, '.');
            while (it.next()) |name| try segments.append(a, .{ .field = name });
        }
        var unknown_at = try segments.clone(a);
        if (try pass.firstUnknown(v, &unknown_at)) {
            if (diagnostics) |d| {
                var text: std.Io.Writer.Allocating = .init(a);
                Ast.formatPath(unknown_at.items, &text.writer) catch return error.OutOfMemory;
                try d.add(tree, tree.locatePath(unknown_at.items), "'{s}' is only known in a later pass", .{text.written()});
            }
            return error.NotKnownYet;
        }
        return typed.convertAt(T, a, tree, v, segments.items, diagnostics);
    }

    /// Finds the first part of `v` that isn't known yet; `path` leads to it.
    fn firstUnknown(pass: *const Pass, v: Value, path: *std.ArrayList(Ast.PathSegment)) Allocator.Error!bool {
        const a = pass.arena.allocator();
        switch (v.resolved()) {
            .unknown => return true,
            // A pending opaque value: its view isn't known yet.
            .@"opaque" => |o| {
                var ctx: value_types.Context = .{ .arena = a };
                const view = o.view(&ctx) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CallFailed => return false,
                };
                return if (view) |plain| pass.firstUnknown(plain, path) else false;
            },
            .list => |items| for (items, 0..) |item, i| {
                try path.append(a, .{ .index = i });
                if (try pass.firstUnknown(item, path)) return true;
                _ = path.pop();
            },
            .object => |fields| for (fields) |f| {
                try path.append(a, .{ .field = f.name });
                if (try pass.firstUnknown(f.value, path)) return true;
                _ = path.pop();
            },
            .@"union" => |u| {
                try path.append(a, .{ .field = u.name });
                if (try pass.firstUnknown(u.val.*, path)) return true;
                _ = path.pop();
            },
            else => {},
        }
        return false;
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// A package manager in miniature: `pkg.system("gcc")` describes a
/// dependency; once fetched, its `exe` is known.
const TestPkg = struct {
    const Data = struct { name: []const u8, exe: ?[]const u8 };
    /// What has been fetched so far (null: nothing, pass 1).
    fetched: ?[]const u8 = null,

    const view_type: Type = .@"struct"("", &.{
        .{ .name = "name", .type = &.string },
        .{ .name = "exe", .type = &.string },
    });
    const package_type: Type = .@"opaque"(
        "Package",
        "A package.",
        &.{},
        .{
            .value_type = &view_type,
            .coercions = &.{
                .to(&view_type, view),
            },
        },
    );

    fn system(ctx: *value_types.Context, args: []const Value) value_types.Error!Value {
        const state: *const TestPkg = @ptrCast(@alignCast(ctx.userdata.?));
        const name = try ctx.expectSingleArg([]const u8, args);
        const data = try ctx.arena.create(Data);
        data.* = .{ .name = name, .exe = if (state.fetched) |dir| try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ dir, name }) else null };
        const o = try ctx.arena.create(value_types.Opaque);
        o.* = .of(&package_type, data);
        return .{ .@"opaque" = o };
    }

    fn view(ctx: *value_types.Context, val: Value) value_types.Error!Value {
        const data: *const Data = @ptrCast(@alignCast(val.@"opaque".userdata.?));
        // Not fetched: pending.
        const exe = data.exe orelse return .{ .unknown = &view_type };
        const fields = try ctx.arena.alloc(Value.Field, 2);
        fields[0] = .{ .name = "name", .value = .{ .string = data.name } };
        fields[1] = .{ .name = "exe", .value = .{ .string = exe } };
        return .{ .object = fields };
    }

    fn module(state: *TestPkg, gpa: Allocator) !Module {
        var lib: Module = .{};
        try lib.put(gpa, "Package", .{ .type = &package_type }, "");
        try lib.addFunction(gpa, "system", .{ .call = system, .userdata = state, .params = &.{&.string}, .returns = &package_type }, "");
        return lib;
    }
};

test "a document read in passes" {
    const gpa = testing.allocator;
    const Meta = struct { name: []const u8, version: []const u8 };
    const schema: Type = .@"struct"("", &.{
        .{ .name = "meta", .type = typed.schemaOf(Meta) },
        .{ .name = "deps", .type = &comptime Type.map(&TestPkg.package_type) },
        .{ .name = "build", .type = &.string },
    });
    var doc = try Document.init(gpa,
        \\use pkg
        \\meta{ name: "hello", version: "0.1" }
        \\deps{ gcc: pkg.system("gcc") }
        \\use gcc: deps.gcc
        \\build: "$gcc.exe -o $meta.name"
    , .{ .schema = &schema });
    defer doc.deinit();

    // Pass 1: nothing fetched yet.
    var state: TestPkg = .{};
    var lib = try state.module(gpa);
    defer lib.deinit(gpa);
    var first = try doc.evaluate(&.{.{ .name = "pkg", .module = &lib }});
    defer first.deinit();
    try testing.expect(first.ok());
    const meta = try first.get(Meta, "meta", null);
    try testing.expectEqualStrings("hello", meta.name);
    // The dependencies to fetch, as the runner described them.
    const gcc = first.value("deps.gcc").?.@"opaque";
    const data: *const TestPkg.Data = @ptrCast(@alignCast(gcc.userdata.?));
    try testing.expectEqualStrings("gcc", data.name);
    try testing.expect(!try first.isKnown("deps"));
    // `build` uses a dependency: only known later.
    var diagnostics: typed.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    try testing.expectError(error.NotKnownYet, first.get([]const u8, "build", &diagnostics));
    try testing.expectEqualStrings("'build' is only known in a later pass", diagnostics.messages.items[0].text);
    try testing.expectEqual(@as(u32, 5), diagnostics.messages.items[0].line);

    // Pass 2: fetched.
    state.fetched = "/opt/pkg";
    var second = try doc.evaluate(&.{.{ .name = "pkg", .module = &lib }});
    defer second.deinit();
    try testing.expect(try second.isKnown(""));
    try testing.expectEqualStrings("/opt/pkg/gcc -o hello", try second.get([]const u8, "build", null));
}

test "problems in a pass" {
    const gpa = testing.allocator;
    var state: TestPkg = .{};
    var lib = try state.module(gpa);
    defer lib.deinit(gpa);
    const schema: Type = .@"struct"("", &.{.{ .name = "port", .type = &.string }});
    var doc = try Document.init(gpa, "use pkg\nport: pkg.system(\"x\").exe + 1", .{ .schema = &schema });
    defer doc.deinit();
    var pass = try doc.evaluate(&.{.{ .name = "pkg", .module = &lib }});
    defer pass.deinit();
    // Type errors show up in the first pass, before anything is fetched.
    try testing.expect(!pass.ok());
    var diagnostics: typed.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    try pass.report(&diagnostics);
    try testing.expectEqualStrings("cannot apply '+' to a string and an integer", diagnostics.messages.items[0].text);
}

/// Counts how often its functions run, to see what a pass evaluates again.
const Counting = struct {
    known_calls: usize = 0,
    wrap_calls: usize = 0,
    flaky_calls: usize = 0,
    /// `flaky` fails until then.
    ready: bool = false,

    const box_type: Type = .@"opaque"("Box", "Wraps any value.", &.{}, .{});

    fn state(ctx: *value_types.Context) *Counting {
        return @ptrCast(@alignCast(ctx.userdata.?));
    }

    fn known(ctx: *value_types.Context, args: []const Value) value_types.Error!Value {
        state(ctx).known_calls += 1;
        return args[0];
    }

    /// A known value made from any value, also a pending one.
    fn wrap(ctx: *value_types.Context, _: []const Value) value_types.Error!Value {
        state(ctx).wrap_calls += 1;
        const o = try ctx.arena.create(value_types.Opaque);
        o.* = .of(&box_type, null);
        return .{ .@"opaque" = o };
    }

    fn flaky(ctx: *value_types.Context, _: []const Value) value_types.Error!Value {
        const s = state(ctx);
        s.flaky_calls += 1;
        if (!s.ready) return ctx.fail("not ready", .{});
        return .{ .string = "ready" };
    }

    fn module(s: *Counting, gpa: Allocator) !Module {
        var lib: Module = .{};
        try lib.addFunction(gpa, "known", .{ .call = known, .userdata = s, .params = &.{&.string}, .returns = &.string }, "");
        try lib.addFunction(gpa, "wrap", .{ .call = wrap, .userdata = s, .accepts_unknown = true, .returns = &box_type }, "");
        try lib.addFunction(gpa, "flaky", .{ .call = flaky, .userdata = s, .params = &.{}, .returns = &.string }, "");
        // A member only known later.
        try lib.put(gpa, "later", .{ .unknown = &.string }, "");
        return lib;
    }
};

test "passes keep what is known" {
    const gpa = testing.allocator;
    var pkg_state: TestPkg = .{};
    var pkg = try pkg_state.module(gpa);
    defer pkg.deinit(gpa);
    var counting: Counting = .{};
    var count = try counting.module(gpa);
    defer count.deinit(gpa);
    const libraries: []const Module.Named = &.{ .{ .name = "pkg", .module = &pkg }, .{ .name = "count", .module = &count } };

    var doc = try Document.init(gpa,
        \\use pkg, use count
        \\a: count.known("a")
        \\deps{ gcc: pkg.system("gcc"), zlib: count.known("z") }
        \\box: count.wrap(deps.gcc)
        \\c: count.known(a)
        \\later: count.known(count.later)
        \\f: count.flaky()
    , .{});
    defer doc.deinit();

    var first = try doc.evaluate(libraries);
    defer first.deinit();
    try testing.expect(!first.ok()); // `f` isn't ready.
    try testing.expectEqual(@as(usize, 3), counting.known_calls); // a, deps.zlib, c
    try testing.expectEqual(@as(usize, 1), counting.wrap_calls);
    try testing.expectEqual(@as(usize, 1), counting.flaky_calls);

    // Pass 2: `a`, `deps.zlib`, `c` and the `use` bindings are kept. `deps`
    // (pending), `box` (made from a pending value), `later` (an unknown
    // member) and `f` (failed) are evaluated again.
    pkg_state.fetched = "/opt";
    counting.ready = true;
    var second = try doc.evaluate(libraries);
    defer second.deinit();
    try testing.expect(second.ok());
    try testing.expectEqual(@as(usize, 3), counting.known_calls);
    try testing.expectEqual(@as(usize, 2), counting.wrap_calls);
    try testing.expectEqual(@as(usize, 2), counting.flaky_calls);
    const gcc: *const TestPkg.Data = @ptrCast(@alignCast(second.value("deps.gcc").?.@"opaque".userdata.?));
    try testing.expectEqualStrings("/opt/gcc", gcc.exe.?);
    try testing.expectEqualStrings("z", try second.get([]const u8, "deps.zlib", null));
    try testing.expectEqualStrings("ready", try second.get([]const u8, "f", null));
    // The first pass's problems stay valid.
    var diagnostics: typed.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    try first.report(&diagnostics);
    try testing.expectEqualStrings("not ready", diagnostics.messages.items[0].text);

    // Other libraries: everything is resolved and evaluated again.
    var extra: Module = .{};
    defer extra.deinit(gpa);
    const more: []const Module.Named = &.{ libraries[0], libraries[1], .{ .name = "extra", .module = &extra } };
    var third = try doc.evaluate(more);
    defer third.deinit();
    try testing.expect(third.ok());
    try testing.expectEqual(@as(usize, 6), counting.known_calls);
}
