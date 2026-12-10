const std = @import("std");

const Module = std.Build.Module;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const entry_opt = b.option([]const u8, "entry", "Default entry package DLL path");

    const build_options = b.addOptions();
    build_options.addOption(?[]const u8, "entry", entry_opt);

    const sdk_mod = b.addModule("sdk", .{
        .root_source_file = b.path("sdk/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const entity_store_mod = b.createModule(.{
        .root_source_file = b.path("src/entity_store/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    entity_store_mod.addImport("sdk", sdk_mod);

    const threads_mod = b.createModule(.{
        .root_source_file = b.path("src/threads/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const entity_link_mod = b.createModule(.{
        .root_source_file = b.path("src/entity_link/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    entity_link_mod.addImport("sdk", sdk_mod);
    entity_link_mod.addImport("entity_store", entity_store_mod);

    const entity_system_mod = b.createModule(.{
        .root_source_file = b.path("src/entity_system/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    entity_system_mod.addImport("sdk", sdk_mod);
    entity_system_mod.addImport("threads", threads_mod);
    entity_system_mod.addImport("entity_store", entity_store_mod);
    entity_system_mod.addImport("entity_link", entity_link_mod);

    const entity_package_mod = b.createModule(.{
        .root_source_file = b.path("src/entity_package/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    entity_package_mod.addImport("sdk", sdk_mod);
    entity_package_mod.addImport("entity_store", entity_store_mod);

    const entity_pipeline_mod = b.createModule(.{
        .root_source_file = b.path("src/entity_pipeline/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    entity_pipeline_mod.addImport("sdk", sdk_mod);
    entity_pipeline_mod.addImport("threads", threads_mod);
    entity_pipeline_mod.addImport("entity_store", entity_store_mod);
    entity_pipeline_mod.addImport("entity_package", entity_package_mod);
    entity_pipeline_mod.addImport("entity_system", entity_system_mod);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addOptions("build_options", build_options);
    exe_mod.addImport("sdk", sdk_mod);
    exe_mod.addImport("threads", threads_mod);
    exe_mod.addImport("entity_store", entity_store_mod);
    exe_mod.addImport("entity_link", entity_link_mod);
    exe_mod.addImport("entity_system", entity_system_mod);
    exe_mod.addImport("entity_pipeline", entity_pipeline_mod);
    exe_mod.addImport("entity_package", entity_package_mod);

    const exe = b.addExecutable(.{
        .name = "DriverCore",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run DriverCore");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const test_step = b.step("test", "Run DriverCore unit tests");
    const core_modules = [_]*Module{
        sdk_mod,
        threads_mod,
        entity_store_mod,
        entity_link_mod,
        entity_system_mod,
        entity_pipeline_mod,
        entity_package_mod,
        exe_mod,
    };
    for (core_modules) |mod| {
        test_step.dependOn(&(b.addRunArtifact(b.addTest(.{ .root_module = mod }))).step);
    }
}
