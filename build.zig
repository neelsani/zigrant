const std = @import("std");
const sokol = @import("sokol");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const dep_sokol = b.dependency("sokol", .{ .target = target, .optimize = optimize });
    const mod_sokol = dep_sokol.module("sokol");

    // Cross-compile the GLSL shader to every backend we ship on:
    // Metal (macOS), HLSL5 (Windows/D3D11), GLSL 4.10 (Linux/GL).
    const mod_shd = try sokol.shdc.createModule(b, "shader", mod_sokol, .{
        .shdc_dep = dep_sokol.builder.dependency("shdc", .{}),
        .input = "src/shaders/world.glsl",
        .output = "shader.zig",
        .slang = .{ .glsl410 = true, .metal_macos = true, .hlsl5 = true },
    });

    // NOTE: the generated shader module reaches our math types through
    // `@import("root").math`, so main.zig must re-export `math`.

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "sokol", .module = mod_sokol },
            .{ .name = "shader", .module = mod_shd },
        },
    });
    const exe = b.addExecutable(.{ .name = "zigrant", .root_module = exe_mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run the game").dependOn(&run.step);

    // Simulation tests (no graphics needed).
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = test_mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
