const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const enable_lsp = b.option(bool, "lsp", "Build the language server (fetches lsp_kit)") orelse false;

    // Library module, usable by the CLI, the language server and dependents.
    const mod = b.addModule("sdn", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    // Lets tests `@embedFile("test.sdn")` the showcase file.
    mod.addAnonymousImport("test.sdn", .{ .root_source_file = b.path("test.sdn") });
    mod.addAnonymousImport("test_schema.sdn", .{ .root_source_file = b.path("test_schema.sdn") });
    mod.addAnonymousImport("test_lib.sdn", .{ .root_source_file = b.path("test_lib.sdn") });

    // The language server is its own module, so programs that embed sdn
    // only pull in lsp_kit when they ask for it (`.lsp = true`).
    var lsp_mod: ?*std.Build.Module = null;
    if (enable_lsp) {
        if (b.lazyDependency("lsp_kit", .{ .target = target, .optimize = optimize })) |lsp_kit| {
            lsp_mod = b.addModule("sdn_lsp", .{
                .root_source_file = b.path("src/lsp/Server.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "sdn", .module = mod },
                    .{ .name = "lsp", .module = lsp_kit.module("lsp") },
                },
            });
        }
    }

    const build_options = b.addOptions();
    build_options.addOption(bool, "lsp", lsp_mod != null);

    const exe = b.addExecutable(.{
        .name = "sdn",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "sdn", .module = mod },
                .{ .name = "build_options", .module = build_options.createModule() },
            },
        }),
        .use_llvm = true,
    });
    if (lsp_mod) |m| exe.root_module.addImport("sdn_lsp", m);
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // An example of a program that reads SDN with its own schema and
    // library and describes them for the language server.
    const example = b.addExecutable(.{
        .name = "example-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/runner/runner.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "sdn", .module = mod }},
        }),
        .use_llvm = true,
    });
    const example_step = b.step("example-runner", "Build the example runner (examples/runner/runner.zig)");
    example_step.dependOn(&b.addInstallArtifact(example, .{}).step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module })).step);
    if (lsp_mod) |m| test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
}
