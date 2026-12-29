const std = @import("std");
const sokol = @import("sokol");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // --- shared simulation + protocol (no graphics)
    const mod_shared = b.createModule(.{
        .root_source_file = b.path("src/shared/shared.zig"),
        .target = target,
        .optimize = optimize,
    });

    // --- server library (also embedded in the client for local practice)
    const mod_server_lib = b.createModule(.{
        .root_source_file = b.path("src/server/server.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "shared", .module = mod_shared }},
    });

    // --- dedicated server binary: headless, no sokol
    const server_exe = b.addExecutable(.{
        .name = "zigrant-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/server/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "shared", .module = mod_shared }},
        }),
    });
    b.installArtifact(server_exe);

    // --- client binary
    const dep_sokol = b.dependency("sokol", .{ .target = target, .optimize = optimize });
    const mod_sokol = dep_sokol.module("sokol");
    // One GLSL source, compiled for Metal (macOS), HLSL5 (Windows), GLSL 4.10 (Linux).
    // The generated module reaches our math types via `@import("root").math`.
    const mod_shd = try sokol.shdc.createModule(b, "shader", mod_sokol, .{
        .shdc_dep = dep_sokol.builder.dependency("shdc", .{}),
        .input = "src/client/shaders/world.glsl",
        .output = "shader.zig",
        .slang = .{ .glsl410 = true, .metal_macos = true, .hlsl5 = true },
    });
    const mod_post = try sokol.shdc.createModule(b, "post_shader", mod_sokol, .{
        .shdc_dep = dep_sokol.builder.dependency("shdc", .{}),
        .input = "src/client/shaders/post.glsl",
        .output = "post_shader.zig",
        .slang = .{ .glsl410 = true, .metal_macos = true, .hlsl5 = true },
    });
    const mod_assets = b.createModule(.{ .root_source_file = b.path("assets/assets.zig") });
    const client_exe = b.addExecutable(.{
        .name = "zigrant",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/client/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "sokol", .module = mod_sokol },
                .{ .name = "shader", .module = mod_shd },
                .{ .name = "post_shader", .module = mod_post },
                .{ .name = "assets", .module = mod_assets },
                .{ .name = "shared", .module = mod_shared },
                .{ .name = "server", .module = mod_server_lib },
            },
        }),
    });
    client_exe.root_module.addCSourceFile(.{ .file = b.path("third_party/stb/stb_image_impl.c"), .flags = &.{"-O2"} });
    client_exe.root_module.addIncludePath(b.path("third_party/stb"));
    client_exe.root_module.link_libc = true;
    b.installArtifact(client_exe);

    const run_client = b.addRunArtifact(client_exe);
    run_client.step.dependOn(b.getInstallStep());
    b.step("run", "Run the game client").dependOn(&run_client.step);

    const run_server = b.addRunArtifact(server_exe);
    run_server.step.dependOn(b.getInstallStep());
    b.step("server", "Run the dedicated server").dependOn(&run_server.step);

    // --- tests: shared sim/protocol + client/server over real loopback UDP
    const test_step = b.step("test", "Run unit and networking tests");
    const shared_tests = b.addTest(.{ .root_module = mod_shared });
    test_step.dependOn(&b.addRunArtifact(shared_tests).step);
    const net_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/client/net_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "shared", .module = mod_shared },
                .{ .name = "server", .module = mod_server_lib },
            },
        }),
    });
    test_step.dependOn(&b.addRunArtifact(net_tests).step);
}
