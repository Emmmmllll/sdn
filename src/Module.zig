//! A module: members that documents can `use` (functions, constants, units
//! and nested modules), optionally with its own value. A library is a
//! top-level module under a name (`Named`, e.g. `std`); it may consist of
//! several nested modules. Modules are built and edited by the host program
//! before evaluation:
//!
//!     var std_lib = try sdn.createStdLibrary(gpa);
//!     defer std_lib.deinit(gpa);
//!     try std_lib.getModule("math").?.put(gpa, "tau", .{ .float = std.math.tau }, "2π");
//!     _ = std_lib.remove(gpa, "os");

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("Value.zig").Value;
const Function = @import("Value.zig").Function;

const Module = @This();

doc: []const u8 = "",
members: std.StringArrayHashMapUnmanaged(Member) = .empty,
/// The module's own value, used where the module is used as a value
/// (`x: std.os`, `std.os(...)`, output). Members still work alongside it;
/// a name that isn't a member is looked up in the value's fields.
/// Borrowed, like member values, unless it came from `submodule`.
value: ?Value = null,
/// Set when `value` is a function this module frees (see `submodule`).
owns_value: bool = false,
/// The library file this module was loaded from, if any. Editors jump
/// there; modules without a file can be written out with `libgen.zig`.
source_path: ?[]const u8 = null,

pub const Member = struct {
    value: Value,
    doc: []const u8 = "",
    /// Set for modules and functions created with `addModule` and
    /// `addFunction`, which this module frees.
    owned: bool = false,
    /// Where the member is declared in `source_path`.
    location: ?Location = null,
};

/// A position in a library file. 0-based; columns in bytes.
pub const Location = struct {
    line: u32,
    column: u32,
    end_column: u32,
};

/// A library: a top-level module under the name documents import it
/// with (`use std`).
pub const Named = struct {
    name: []const u8,
    module: *const Module,
};

/// Frees the member names and everything created with `addLibrary` and
/// `addFunction`.
/// Values themselves are borrowed and must outlive the module.
pub fn deinit(lib: *Module, gpa: Allocator) void {
    lib.freeValue(gpa);
    for (lib.members.keys(), lib.members.values()) |name, *member| {
        freeMember(gpa, member);
        gpa.free(name);
    }
    lib.members.deinit(gpa);
    lib.* = undefined;
}

fn freeMember(gpa: Allocator, member: *Member) void {
    if (!member.owned) return;
    switch (member.value) {
        .module => |l| {
            const nested: *Module = @constCast(l);
            nested.deinit(gpa);
            gpa.destroy(nested);
        },
        .function => |f| gpa.destroy(f),
        else => unreachable,
    }
}

fn freeValue(lib: *Module, gpa: Allocator) void {
    if (lib.owns_value) gpa.destroy(lib.value.?.function);
    lib.owns_value = false;
}

/// Sets the module's own value. The value is borrowed.
pub fn setValue(lib: *Module, gpa: Allocator, value: ?Value) void {
    lib.freeValue(gpa);
    lib.value = value;
}

/// The nested module `name`, for adding members below it. A member that
/// isn't a module yet becomes one, with its old value as the module's own
/// value, so `std.os` keeps its value when `std.os.theme` is added. Returns
/// null if `name` is a module this module doesn't own.
pub fn submodule(lib: *Module, gpa: Allocator, name: []const u8) Allocator.Error!?*Module {
    if (lib.getModule(name)) |nested| return nested;
    if (lib.members.getPtr(name)) |member| {
        if (member.value == .module) return null;
        const nested = try gpa.create(Module);
        // The old value moves into the module, with its ownership.
        nested.* = .{ .doc = member.doc, .value = member.value, .owns_value = member.owned };
        member.* = .{ .value = .{ .module = nested }, .doc = member.doc, .owned = true };
        return nested;
    }
    return try lib.addModule(gpa, name, "");
}

/// Adds or replaces a member.
pub fn put(lib: *Module, gpa: Allocator, name: []const u8, value: Value, doc: []const u8) Allocator.Error!void {
    try lib.putMember(gpa, name, .{ .value = value, .doc = doc });
}

fn putMember(lib: *Module, gpa: Allocator, name: []const u8, member: Member) Allocator.Error!void {
    const entry = try lib.members.getOrPut(gpa, name);
    if (entry.found_existing) {
        freeMember(gpa, entry.value_ptr);
    } else {
        entry.key_ptr.* = gpa.dupe(u8, name) catch |err| {
            lib.members.swapRemoveAt(entry.index);
            return err;
        };
    }
    entry.value_ptr.* = member;
}

/// Adds (or replaces) an empty nested module and returns it for filling.
pub fn addModule(lib: *Module, gpa: Allocator, name: []const u8, doc: []const u8) Allocator.Error!*Module {
    const nested = try gpa.create(Module);
    errdefer gpa.destroy(nested);
    nested.* = .{ .doc = doc };
    try lib.putMember(gpa, name, .{ .value = .{ .module = nested }, .doc = doc, .owned = true });
    return nested;
}

/// Adds (or replaces) a function. `userdata` is passed back to `call`.
pub fn addFunction(
    lib: *Module,
    gpa: Allocator,
    name: []const u8,
    function: Function,
    doc: []const u8,
) Allocator.Error!void {
    const f = try gpa.create(Function);
    errdefer gpa.destroy(f);
    f.* = function;
    try lib.putMember(gpa, name, .{ .value = .{ .function = f }, .doc = doc, .owned = true });
}

pub fn get(lib: *const Module, name: []const u8) ?*const Member {
    return lib.members.getPtr(name);
}

/// A nested module created with `addModule`, for editing.
pub fn getModule(lib: *Module, name: []const u8) ?*Module {
    const member = lib.members.getPtr(name) orelse return null;
    if (!member.owned or member.value != .module) return null;
    return @constCast(member.value.module);
}

/// Removes a member. Returns whether it existed.
pub fn remove(lib: *Module, gpa: Allocator, name: []const u8) bool {
    const index = lib.members.getIndex(name) orelse return false;
    const key = lib.members.keys()[index];
    freeMember(gpa, &lib.members.values()[index]);
    lib.members.orderedRemoveAt(index);
    gpa.free(key);
    return true;
}

test "build and edit a module" {
    const gpa = std.testing.allocator;
    var lib: Module = .{};
    defer lib.deinit(gpa);

    const math = try lib.addModule(gpa, "math", "");
    try math.put(gpa, "pi", .{ .float = std.math.pi }, "");
    try lib.put(gpa, "answer", .{ .int = 42 }, "");

    try std.testing.expectEqual(@as(f64, std.math.pi), lib.getModule("math").?.get("pi").?.value.float);
    // Replacing a nested module frees the old one.
    _ = try lib.addModule(gpa, "math", "");
    try std.testing.expect(lib.getModule("math").?.get("pi") == null);
    try std.testing.expect(lib.remove(gpa, "math"));

    // A member that gets members of its own keeps its value.
    try lib.addFunction(gpa, "screen", .{ .call = undefined }, "");
    const screen = (try lib.submodule(gpa, "screen")).?;
    try screen.put(gpa, "width", .{ .int = 800 }, "");
    try std.testing.expect(screen.value.? == .function);
    try std.testing.expect(lib.get("screen").?.value.module.get("width") != null);
    try std.testing.expect(!lib.remove(gpa, "math"));
    try std.testing.expectEqual(@as(i64, 42), lib.get("answer").?.value.int);
}
