const std = @import("std");
const sokol = @import("sokol");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // `zig build -Dtarget=wasm32-emscripten` builds the browser version
    // (practice against bots, with the server running inside the page)
    const is_web = target.result.os.tag == .emscripten;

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
    if (!is_web) b.installArtifact(server_exe);
    const run_server = b.addRunArtifact(server_exe);
    run_server.step.dependOn(b.getInstallStep());
    b.step("server", "Run the dedicated server").dependOn(&run_server.step);

    // zigrant-load: headless clients for load-testing a lobby server
    // (zig-out/bin/zigrant-load --server wss://.../play --rooms 4)
    if (!is_web) {
        const load_exe = b.addExecutable(.{
            .name = "zigrant-load",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/client/loadtest.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "shared", .module = mod_shared }},
            }),
        });
        b.installArtifact(load_exe);
    }

    // -Dserver-only: just the dedicated server and the tests (servers don't
    // need the client's graphics and sound libraries)
    const server_only = b.option(bool, "server-only", "Build only the dedicated server") orelse false;
    addTests(b, target, optimize, is_web, mod_shared, mod_server_lib);
    if (server_only) return;

    // --- client binary
    const dep_sokol = b.dependency("sokol", .{ .target = target, .optimize = optimize });
    const mod_sokol = dep_sokol.module("sokol");
    // One GLSL source, compiled for Metal (macOS), HLSL5 (Windows), GLSL 4.10 (Linux).
    // The generated module reaches our math types via `@import("root").math`.
    const mod_shd = try sokol.shdc.createModule(b, "shader", mod_sokol, .{
        .shdc_dep = dep_sokol.builder.dependency("shdc", .{}),
        .input = "src/client/shaders/world.glsl",
        .output = "shader.zig",
        .slang = .{ .glsl410 = true, .glsl300es = true, .metal_macos = true, .hlsl5 = true },
    });
    const mod_post = try sokol.shdc.createModule(b, "post_shader", mod_sokol, .{
        .shdc_dep = dep_sokol.builder.dependency("shdc", .{}),
        .input = "src/client/shaders/post.glsl",
        .output = "post_shader.zig",
        .slang = .{ .glsl410 = true, .glsl300es = true, .metal_macos = true, .hlsl5 = true },
    });
    const mod_assets = b.createModule(.{ .root_source_file = b.path("assets/assets.zig") });
    const mod_client = b.createModule(.{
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
    });
    mod_client.addCSourceFile(.{ .file = b.path("third_party/stb/stb_image_impl.c"), .flags = &.{ "-O2", "-fno-sanitize=undefined" } });
    mod_client.addIncludePath(b.path("third_party/stb"));
    mod_client.link_libc = true;

    if (is_web) {
        // Zig code becomes a static library; emcc links it with sokol into
        // zig-out/web/zigrant.{html,js,wasm}
        const emsdk = dep_sokol.builder.dependency("emsdk", .{});
        // -Dsystem-emsdk: the emsdk folder already holds a toolchain (the Nix
        // package fills it from nixpkgs' emscripten), so don't download one
        const system_emsdk = b.option(bool, "system-emsdk", "Use the emscripten already in the emsdk package folder") orelse false;
        const emsdk_setup = if (system_emsdk) &b.addSystemCommand(&.{"true"}).step else sokol.emSdkInstallStep(b, emsdk, .{});
        mod_client.addSystemIncludePath(emsdk.path("upstream/emscripten/cache/sysroot/include"));
        const client_lib = b.addLibrary(.{ .name = "zigrant", .root_module = mod_client });
        client_lib.step.dependOn(emsdk_setup);
        const link = try sokol.emLinkStep(b, .{
            .lib_main = client_lib,
            .target = target,
            .optimize = optimize,
            .emsdk = emsdk,
            .use_webgl2 = true,
            .use_emmalloc = true,
            .use_filesystem = true,
            .release_use_closure = false,
            .shell_file_path = b.path("web/shell.html"),
            .js_libraries = &.{ b.path("web/storage.js"), b.path("web/net.js"), b.path("web/auth.js") },
            .extra_args = &.{ "-sSTACK_SIZE=8MB", "-sALLOW_MEMORY_GROWTH=1", "-sINITIAL_MEMORY=256MB" },
        });
        link.step.dependOn(emsdk_setup);
        b.getInstallStep().dependOn(&link.step);
        // the sculpted art is not embedded on the web (see assets.embed_art):
        // the page fetches it from art/ next to itself
        for ([_][]const u8{ "characters/agents", "props" }) |dir| {
            b.getInstallStep().dependOn(&b.addInstallDirectory(.{
                .source_dir = b.path(b.fmt("assets/{s}", .{dir})),
                .install_dir = .prefix,
                .install_subdir = b.fmt("web/art/{s}", .{dir}),
                .include_extensions = &.{".glb"},
            }).step);
        }
        const run_web = sokol.emRunStep(b, .{ .name = "zigrant", .emsdk = emsdk });
        run_web.step.dependOn(&link.step);
        b.step("run", "Open the web build in a browser").dependOn(&run_web.step);
        return;
    }

    const client_exe = b.addExecutable(.{ .name = "zigrant", .root_module = mod_client });
    b.installArtifact(client_exe);

    const run_client = b.addRunArtifact(client_exe);
    run_client.step.dependOn(b.getInstallStep());
    b.step("run", "Run the game client").dependOn(&run_client.step);
}

/// Unit tests (shared sim, protocol, server) and client/server over real
/// loopback UDP.
fn addTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    is_web: bool,
    mod_shared: *std.Build.Module,
    mod_server_lib: *std.Build.Module,
) void {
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
    if (!is_web) {
        const server_tests = b.addTest(.{ .root_module = mod_server_lib });
        test_step.dependOn(&b.addRunArtifact(server_tests).step);
    }
}
