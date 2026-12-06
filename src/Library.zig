//! A namespace of values that documents can `use`: functions, constants,
//! units and nested libraries. Libraries are built and edited by the host
//! program before evaluation:
//!
//!     var std_lib = try sdn.createStdLibrary(gpa, .{});
//!     defer std_lib.deinit(gpa);
//!     try std_lib.getLibrary("math").?.put(gpa, "tau", .{ .float = std.math.tau }, "2π");
//!     _ = std_lib.remove(gpa, "os");

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("Value.zig").Value;
const Function = @import("Value.zig").Function;

const Library = @This();

doc: []const u8 = "",
members: std.StringArrayHashMapUnmanaged(Member) = .empty,
/// The library's own value, used where the library is used as a value
/// (`x: std.os`, `std.os(...)`, output). Members still work alongside it;
/// a name that isn't a member is looked up in the value's fields.
/// Borrowed, like member values, unless it came from `namespace`.
value: ?Value = null,
/// Set when `value` is a function this library frees (see `namespace`).
owns_value: bool = false,
/// The library file this library was loaded from, if any. Editors jump
/// there; libraries without a file can be written out with `libgen.zig`.
source_path: ?[]const u8 = null,

pub const Member = struct {
    value: Value,
    doc: []const u8 = "",
    /// Set for libraries and functions created with `addLibrary` and
    /// `addFunction`, which this library frees.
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

/// A library under the name documents import it with (`use std`).
pub const Named = struct {
    name: []const u8,
    library: *const Library,
};

/// Frees the member names and everything created with `addLibrary` and
/// `addFunction`.
/// Values themselves are borrowed and must outlive the library.
pub fn deinit(lib: *Library, gpa: Allocator) void {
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
        .library => |l| {
            const nested: *Library = @constCast(l);
            nested.deinit(gpa);
            gpa.destroy(nested);
        },
        .function => |f| gpa.destroy(f),
        else => unreachable,
    }
}

fn freeValue(lib: *Library, gpa: Allocator) void {
    if (lib.owns_value) gpa.destroy(lib.value.?.function);
    lib.owns_value = false;
}

/// Sets the library's own value. The value is borrowed.
pub fn setValue(lib: *Library, gpa: Allocator, value: ?Value) void {
    lib.freeValue(gpa);
    lib.value = value;
}

/// The nested library `name`, for adding members below it. A member that
/// isn't a library yet becomes one, with its old value as the library's own
/// value, so `std.os` keeps its value when `std.os.theme` is added. Returns
/// null if `name` is a library this library doesn't own.
pub fn namespace(lib: *Library, gpa: Allocator, name: []const u8) Allocator.Error!?*Library {
    if (lib.getLibrary(name)) |nested| return nested;
    if (lib.members.getPtr(name)) |member| {
        if (member.value == .library) return null;
        const nested = try gpa.create(Library);
        // The old value moves into the library, with its ownership.
        nested.* = .{ .doc = member.doc, .value = member.value, .owns_value = member.owned };
        member.* = .{ .value = .{ .library = nested }, .doc = member.doc, .owned = true };
        return nested;
    }
    return try lib.addNamespace(gpa, name, "");
}

/// Adds or replaces a member.
pub fn put(lib: *Library, gpa: Allocator, name: []const u8, value: Value, doc: []const u8) Allocator.Error!void {
    try lib.putMember(gpa, name, .{ .value = value, .doc = doc });
}

fn putMember(lib: *Library, gpa: Allocator, name: []const u8, member: Member) Allocator.Error!void {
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

/// Adds (or replaces) an empty nested library and returns it for filling.
pub fn addNamespace(lib: *Library, gpa: Allocator, name: []const u8, doc: []const u8) Allocator.Error!*Library {
    const nested = try gpa.create(Library);
    errdefer gpa.destroy(nested);
    nested.* = .{ .doc = doc };
    try lib.putMember(gpa, name, .{ .value = .{ .library = nested }, .doc = doc, .owned = true });
    return nested;
}

/// Adds (or replaces) a function. `userdata` is passed back to `call`.
pub fn addFunction(
    lib: *Library,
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

pub fn get(lib: *const Library, name: []const u8) ?*const Member {
    return lib.members.getPtr(name);
}

/// A nested library created with `addLibrary`, for editing.
pub fn getLibrary(lib: *Library, name: []const u8) ?*Library {
    const member = lib.members.getPtr(name) orelse return null;
    if (!member.owned or member.value != .library) return null;
    return @constCast(member.value.library);
}

/// Removes a member. Returns whether it existed.
pub fn remove(lib: *Library, gpa: Allocator, name: []const u8) bool {
    const index = lib.members.getIndex(name) orelse return false;
    const key = lib.members.keys()[index];
    freeMember(gpa, &lib.members.values()[index]);
    lib.members.orderedRemoveAt(index);
    gpa.free(key);
    return true;
}

test "build and edit a library" {
    const gpa = std.testing.allocator;
    var lib: Library = .{};
    defer lib.deinit(gpa);

    const math = try lib.addLibrary(gpa, "math", "");
    try math.put(gpa, "pi", .{ .float = std.math.pi }, "");
    try lib.put(gpa, "answer", .{ .int = 42 }, "");

    try std.testing.expectEqual(@as(f64, std.math.pi), lib.getLibrary("math").?.get("pi").?.value.float);
    // Replacing a nested library frees the old one.
    _ = try lib.addLibrary(gpa, "math", "");
    try std.testing.expect(lib.getLibrary("math").?.get("pi") == null);
    try std.testing.expect(lib.remove(gpa, "math"));

    // A member that gets members of its own keeps its value.
    try lib.addFunction(gpa, "screen", .{ .call = undefined }, "");
    const screen = (try lib.namespace(gpa, "screen")).?;
    try screen.put(gpa, "width", .{ .int = 800 }, "");
    try std.testing.expect(screen.value.? == .function);
    try std.testing.expect(lib.get("screen").?.value.library.get("width") != null);
    try std.testing.expect(!lib.remove(gpa, "math"));
    try std.testing.expectEqual(@as(i64, 42), lib.get("answer").?.value.int);
}
