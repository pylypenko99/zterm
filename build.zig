const std = @import("std");

/// Modules shared by every platform. They must not refer to an operating system API.
const Shared = struct {
    core: *std.Build.Module,
    render: *std.Build.Module,
    input: *std.Build.Module,
    config: *std.Build.Module,
    app: *std.Build.Module,

    fn init(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) Shared {
        const make = struct {
            fn f(bb: *std.Build, t: std.Build.ResolvedTarget, o: std.lang.Optimize, path: []const u8) *std.Build.Module {
                return bb.createModule(.{ .root_source_file = bb.path(path), .target = t, .optimize = o });
            }
        }.f;
        const s: Shared = .{
            .core = make(b, target, optimize, "src/core/root.zig"),
            .render = make(b, target, optimize, "src/render/root.zig"),
            .input = make(b, target, optimize, "src/input/root.zig"),
            .config = make(b, target, optimize, "src/config/root.zig"),
            .app = make(b, target, optimize, "src/app/root.zig"),
        };
        s.render.addImport("core", s.core);
        s.config.addImport("core", s.core);
        s.config.addImport("input", s.input);
        s.config.addAnonymousImport("default_config", .{ .root_source_file = b.path("docs/zterm.example.toml") });
        s.app.addImport("core", s.core);
        s.app.addImport("input", s.input);
        s.app.addImport("config", s.config);
        s.app.addImport("render", s.render);
        return s;
    }

    fn addTo(s: Shared, m: *std.Build.Module) void {
        m.addImport("core", s.core);
        m.addImport("render", s.render);
        m.addImport("input", s.input);
        m.addImport("config", s.config);
        m.addImport("app", s.app);
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.lang.Optimize, "optimize", "Optimization mode (default fast)") orelse .fast;

    const test_step = b.step("test", "Run the tests of all shared modules");
    for (tests(b, target)) |t| test_step.dependOn(&b.addRunArtifact(t).step);

    if (target.result.os.tag == .windows) {
        windowsApp(b, target, optimize, test_step);
    } else if (target.result.os.tag == .linux and target.result.abi != .musl) {
        linuxApp(b, target, optimize, test_step);
    }

    const bench = b.addExecutable(.{ .name = "zterm-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.installArtifact(bench);
    b.step("bench", "Run the VT core throughput benchmark").dependOn(&b.addRunArtifact(bench).step);

    // Cross-compiled from any system: proves that the shared modules are portable.
    const linux = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl });
    const linux_step = b.step("linux", "Build the Linux PTY benchmark and Linux test binaries");
    const ptybench = b.addExecutable(.{ .name = "zterm-ptybench", .root_module = b.createModule(.{
        .root_source_file = b.path("src/ptybench.zig"),
        .target = linux,
        .optimize = optimize,
    }) });
    Shared.init(b, linux, optimize).addTo(ptybench.root_module);
    linux_step.dependOn(&b.addInstallArtifact(ptybench, .{}).step);
    for (tests(b, linux)) |t| linux_step.dependOn(&b.addInstallArtifact(t, .{}).step);

    // Compile-check the shared Vulkan renderer backend for Linux Wayland (zero SDK deps).
    const linux_gnu = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu });
    const vk_check_shared = Shared.init(b, linux_gnu, optimize);
    const vk_check_mod = b.createModule(.{
        .root_source_file = b.path("src/vk/renderer.zig"),
        .target = linux_gnu,
        .optimize = optimize,
        .link_libc = true,
    });
    vk_check_mod.addImport("core", vk_check_shared.core);
    vk_check_mod.addImport("render", vk_check_shared.render);
    const vk_check_obj = b.addObject(.{ .name = "check-linux-vk", .root_module = vk_check_mod });
    linux_step.dependOn(&vk_check_obj.step);
}

fn tests(b: *std.Build, target: std.Build.ResolvedTarget) [5]*std.Build.Step.Compile {
    const s = Shared.init(b, target, .safe);
    const core_tests = b.createModule(.{ .root_source_file = b.path("src/core/tests.zig"), .target = target, .optimize = .safe });
    return .{
        b.addTest(.{ .name = "test-core", .root_module = core_tests }),
        b.addTest(.{ .name = "test-input", .root_module = s.input }),
        b.addTest(.{ .name = "test-config", .root_module = s.config }),
        b.addTest(.{ .name = "test-render", .root_module = s.render }),
        b.addTest(.{ .name = "test-app", .root_module = s.app }),
    };
}

fn waylandProto(b: *std.Build, xml_path: []const u8, name: []const u8) struct { hdr: std.Build.LazyPath, src: std.Build.LazyPath } {
    const hdr_cmd = b.addSystemCommand(&.{ "wayland-scanner", "client-header", xml_path });
    const hdr = hdr_cmd.addOutputFileArg(b.fmt("{s}-client-protocol.h", .{name}));
    const src_cmd = b.addSystemCommand(&.{ "wayland-scanner", "private-code", xml_path });
    const src = src_cmd.addOutputFileArg(b.fmt("{s}-client-protocol.c", .{name}));
    return .{ .hdr = hdr, .src = src };
}

fn linuxApp(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, test_step: *std.Build.Step) void {
    const protos = [_]struct { xml: []const u8, name: []const u8 }{
        .{ .xml = "/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml", .name = "xdg-shell" },
        .{ .xml = "/usr/share/wayland-protocols/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml", .name = "xdg-decoration-unstable-v1" },
        .{ .xml = "/usr/share/wayland-protocols/unstable/primary-selection/primary-selection-unstable-v1.xml", .name = "primary-selection-unstable-v1" },
        .{ .xml = "/usr/share/wayland-protocols/staging/fractional-scale/fractional-scale-v1.xml", .name = "fractional-scale-v1" },
        .{ .xml = "/usr/share/wayland-protocols/stable/viewporter/viewporter.xml", .name = "viewporter" },
        .{ .xml = "/usr/share/wayland-protocols/unstable/text-input/text-input-unstable-v3.xml", .name = "text-input-unstable-v3" },
        .{ .xml = "/usr/share/wayland-protocols/staging/ext-background-effect/ext-background-effect-v1.xml", .name = "ext-background-effect-v1" },
        .{ .xml = "/usr/share/wayland-protocols/staging/cursor-shape/cursor-shape-v1.xml", .name = "cursor-shape-v1" },
        .{ .xml = "/usr/share/wayland-protocols/unstable/tablet/tablet-unstable-v2.xml", .name = "tablet-unstable-v2" },
        .{ .xml = "/usr/share/wayland-protocols/staging/xdg-activation/xdg-activation-v1.xml", .name = "xdg-activation-v1" },
        .{ .xml = "/usr/share/wayland-protocols/staging/xdg-toplevel-icon/xdg-toplevel-icon-v1.xml", .name = "xdg-toplevel-icon-v1" },
    };

    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/linux/c.h"),
        .target = target,
        .optimize = optimize,
    });
    bindings.addSystemIncludePath(.{ .cwd_relative = "/usr/include/freetype2" });
    bindings.addSystemIncludePath(.{ .cwd_relative = "/usr/include/harfbuzz" });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/linux/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for (protos) |pr| {
        const gen = waylandProto(b, pr.xml, pr.name);
        bindings.addIncludePath(gen.hdr.dirname());
        mod.addIncludePath(gen.hdr.dirname());
        mod.addCSourceFile(.{ .file = gen.src, .flags = &.{} });
    }
    const c_mod = bindings.createModule();
    mod.addImport("c", c_mod);
    const shared = Shared.init(b, target, optimize);
    shared.addTo(mod);
    const vk_mod = b.createModule(.{
        .root_source_file = b.path("src/vk/renderer.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    vk_mod.addImport("core", shared.core);
    vk_mod.addImport("render", shared.render);
    mod.addImport("vk", vk_mod);
    for ([_][]const u8{
        "wayland-client",
        "wayland-cursor",
        "wayland-egl",
        "EGL",
        "GLESv2",
        "xkbcommon",
        "freetype",
        "fontconfig",
        "harfbuzz",
    }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }

    const exe = b.addExecutable(.{ .name = "zterm", .root_module = mod });
    b.installArtifact(exe);
    b.step("run", "Run zterm").dependOn(&b.addRunArtifact(exe).step);

    const client_target = b.resolveTargetQuery(.{ .cpu_arch = target.result.cpu.arch, .os_tag = .linux, .abi = .musl });
    const client_mod = b.createModule(.{
        .root_source_file = b.path("src/linux/client_main.zig"),
        .target = client_target,
        .optimize = optimize,
        .link_libc = false,
    });
    client_mod.addImport("core", Shared.init(b, client_target, optimize).core);
    const client_exe = b.addExecutable(.{ .name = "zterm-client", .root_module = client_mod });
    b.installArtifact(client_exe);

    const font_test_mod = b.createModule(.{
        .root_source_file = b.path("src/linux/font.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    font_test_mod.addImport("c", c_mod);
    font_test_mod.addImport("render", Shared.init(b, target, .safe).render);
    for ([_][]const u8{ "freetype", "fontconfig", "harfbuzz" }) |lib| {
        font_test_mod.linkSystemLibrary(lib, .{});
    }
    const font_tests = b.addTest(.{ .name = "test-linux-font", .root_module = font_test_mod });
    test_step.dependOn(&b.addRunArtifact(font_tests).step);

    const shm_test_mod = b.createModule(.{
        .root_source_file = b.path("src/linux/shm.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    const safe_shared = Shared.init(b, target, .safe);
    shm_test_mod.addImport("c", c_mod);
    shm_test_mod.addImport("core", safe_shared.core);
    shm_test_mod.addImport("render", safe_shared.render);
    shm_test_mod.linkSystemLibrary("wayland-client", .{});
    const shm_tests = b.addTest(.{ .name = "test-linux-shm", .root_module = shm_test_mod });
    test_step.dependOn(&b.addRunArtifact(shm_tests).step);

    const egl_test_mod = b.createModule(.{
        .root_source_file = b.path("src/linux/egl.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    egl_test_mod.addImport("c", c_mod);
    egl_test_mod.addImport("core", safe_shared.core);
    egl_test_mod.addImport("render", safe_shared.render);
    for ([_][]const u8{ "wayland-client", "wayland-egl", "EGL", "GLESv2" }) |lib| {
        egl_test_mod.linkSystemLibrary(lib, .{});
    }
    const egl_tests = b.addTest(.{ .name = "test-linux-egl", .root_module = egl_test_mod });
    test_step.dependOn(&b.addRunArtifact(egl_tests).step);

    const watch_test_mod = b.createModule(.{
        .root_source_file = b.path("src/linux/config_watch.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    const watch_tests = b.addTest(.{ .name = "test-linux-config-watch", .root_module = watch_test_mod });
    test_step.dependOn(&b.addRunArtifact(watch_tests).step);

    const server_test_mod = b.createModule(.{
        .root_source_file = b.path("src/linux/server.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    const server_tests = b.addTest(.{ .name = "test-linux-server", .root_module = server_test_mod });
    test_step.dependOn(&b.addRunArtifact(server_tests).step);

    const portal_test_mod = b.createModule(.{
        .root_source_file = b.path("src/linux/portal_theme.zig"),
        .target = target,
        .optimize = .safe,
    });
    const portal_tests = b.addTest(.{ .name = "test-linux-portal-theme", .root_module = portal_test_mod });
    test_step.dependOn(&b.addRunArtifact(portal_tests).step);

    const vk_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vk/renderer.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    vk_test_mod.addImport("core", safe_shared.core);
    vk_test_mod.addImport("render", safe_shared.render);
    const vk_tests = b.addTest(.{ .name = "test-linux-vk", .root_module = vk_test_mod });
    test_step.dependOn(&b.addRunArtifact(vk_tests).step);
}

fn windowsApp(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, test_step: *std.Build.Step) void {
    // Bindings come from the Windows headers bundled with Zig, so no SDK is needed.
    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/win/win32.h"),
        .target = target,
        .optimize = optimize,
    });
    const c_mod = bindings.createModule();
    const shared = Shared.init(b, target, optimize);
    const vk_mod = b.createModule(.{
        .root_source_file = b.path("src/vk/renderer.zig"),
        .target = target,
        .optimize = optimize,
    });
    vk_mod.addImport("core", shared.core);
    vk_mod.addImport("render", shared.render);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("c", c_mod);
    mod.addImport("vk", vk_mod);
    shared.addTo(mod);
    mod.addWin32ResourceFile(.{ .file = b.path("src/win/zterm.rc") });
    for ([_][]const u8{ "user32", "gdi32", "shell32", "imm32", "dwmapi", "advapi32", "ole32", "opengl32", "dwrite" }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }

    const exe = b.addExecutable(.{ .name = "zterm", .root_module = mod });
    exe.subsystem = .windows;
    b.installArtifact(exe);
    b.step("run", "Run zterm").dependOn(&b.addRunArtifact(exe).step);

    const client_mod = b.createModule(.{
        .root_source_file = b.path("src/win/client_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    client_mod.addImport("c", c_mod);
    client_mod.addImport("core", shared.core);
    const client_exe = b.addExecutable(.{ .name = "zterm-client", .root_module = client_mod });
    client_exe.subsystem = .console;
    b.installArtifact(client_exe);

    const shaders_step = b.step("shaders", "Recompile Vulkan SPIR-V shaders using glslc");
    const compile_vs = b.addSystemCommand(&.{ "glslc", "--target-env=vulkan1.0", "-O", "src/vk/shader.vert", "-o", "src/vk/shader.vert.spv" });
    const compile_fs = b.addSystemCommand(&.{ "glslc", "--target-env=vulkan1.0", "-O", "src/vk/shader.frag", "-o", "src/vk/shader.frag.spv" });
    const compile_ivs = b.addSystemCommand(&.{ "glslc", "--target-env=vulkan1.0", "-O", "src/vk/img.vert", "-o", "src/vk/img.vert.spv" });
    const compile_ifs = b.addSystemCommand(&.{ "glslc", "--target-env=vulkan1.0", "-O", "src/vk/img.frag", "-o", "src/vk/img.frag.spv" });
    shaders_step.dependOn(&compile_vs.step);
    shaders_step.dependOn(&compile_fs.step);
    shaders_step.dependOn(&compile_ivs.step);
    shaders_step.dependOn(&compile_ifs.step);

    const oc_step = b.step("openconsole", "Download latest Microsoft OpenConsole (conpty.dll + OpenConsole.exe) into zig-out/bin");
    const fetch_oc = b.addSystemCommand(&.{
        "powershell.exe",
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        "scripts/fetch-openconsole.ps1",
    });
    oc_step.dependOn(&fetch_oc.step);

    const safe_shared = Shared.init(b, target, .safe);
    const pty_test_mod = b.createModule(.{
        .root_source_file = b.path("src/win/pty.zig"),
        .target = target,
        .optimize = .safe,
    });
    pty_test_mod.addImport("c", c_mod);
    const pty_tests = b.addTest(.{ .name = "test-win-pty", .root_module = pty_test_mod });
    test_step.dependOn(&b.addRunArtifact(pty_tests).step);

    const vk_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vk/renderer.zig"),
        .target = target,
        .optimize = .safe,
    });
    vk_test_mod.addImport("core", safe_shared.core);
    vk_test_mod.addImport("render", safe_shared.render);
    const vk_tests = b.addTest(.{ .name = "test-win-vk", .root_module = vk_test_mod });
    test_step.dependOn(&b.addRunArtifact(vk_tests).step);

    const font_test_mod = b.createModule(.{
        .root_source_file = b.path("src/win/font.zig"),
        .target = target,
        .optimize = .safe,
    });
    font_test_mod.addImport("c", c_mod);
    font_test_mod.addImport("render", safe_shared.render);
    font_test_mod.linkSystemLibrary("dwrite", .{});
    const font_tests = b.addTest(.{ .name = "test-win-font", .root_module = font_test_mod });
    test_step.dependOn(&b.addRunArtifact(font_tests).step);

    const shell_ui_test_mod = b.createModule(.{
        .root_source_file = b.path("src/win/shell_ui.zig"),
        .target = target,
        .optimize = .safe,
    });
    shell_ui_test_mod.addImport("c", c_mod);
    shell_ui_test_mod.addImport("core", safe_shared.core);
    shell_ui_test_mod.linkSystemLibrary("ole32", .{});
    shell_ui_test_mod.linkSystemLibrary("shell32", .{});
    const shell_ui_tests = b.addTest(.{ .name = "test-win-shell-ui", .root_module = shell_ui_test_mod });
    test_step.dependOn(&b.addRunArtifact(shell_ui_tests).step);

    const server_test_mod = b.createModule(.{
        .root_source_file = b.path("src/win/server.zig"),
        .target = target,
        .optimize = .safe,
    });
    server_test_mod.addImport("c", c_mod);
    const server_tests = b.addTest(.{ .name = "test-win-server", .root_module = server_test_mod });
    test_step.dependOn(&b.addRunArtifact(server_tests).step);
}
