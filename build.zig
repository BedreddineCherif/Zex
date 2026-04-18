const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const utils_mod = b.createModule(.{
        .root_source_file = b.path("src/utils.zig"),
        .target = target,
        .optimize = optimize,
    });

    const vm_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/mod.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "utils", .module = utils_mod },
        },
    });

    const asm_mod = b.createModule(.{
        .root_source_file = b.path("src/asm/assembler.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vm", .module = vm_mod },
            .{ .name = "utils", .module = utils_mod },
        },
    });

    const compiler_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/mod.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vm", .module = vm_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "zex",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "utils", .module = utils_mod },
                .{ .name = "vm", .module = vm_mod },
                .{ .name = "assembler", .module = asm_mod },
                .{ .name = "compiler", .module = compiler_mod },
            },
        }),
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run");
    run_step.dependOn(&run_cmd.step);
}
