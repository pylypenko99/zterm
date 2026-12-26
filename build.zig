const std = @import("std");

/// Modules shared by every platform. They must not refer to an operating system API.
const Shared = struct {
    core: *std.Build.Module,
    render: *std.Build.Module,
    input: *std.Build.Module,
    config: *std.Build.Module,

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
        };
        s.render.addImport("core", s.core);
        s.config.addImport("core", s.core);
        s.config.addImport("input", s.input);
        return s;
    }

    fn addTo(s: Shared, m: *std.Build.Module) void {
        m.addImport("core", s.core);
        m.addImport("render", s.render);
        m.addImport("input", s.input);
        m.addImport("config", s.config);
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.lang.Optimize, "optimize", "Optimization mode (default fast)") orelse .fast;

    if (target.result.os.tag == .windows) windowsApp(b, target, optimize);

    const bench = b.addExecutable(.{ .name = "zterm-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.installArtifact(bench);
    b.step("bench", "Run the VT core throughput benchmark").dependOn(&b.addRunArtifact(bench).step);

    const test_step = b.step("test", "Run the tests of all shared modules, and of the PTY on Linux");
    for (tests(b, target)) |t| test_step.dependOn(&b.addRunArtifact(t).step);
    if (target.result.os.tag == .linux) test_step.dependOn(&b.addRunArtifact(ptyTests(b, target)).step);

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
    linux_step.dependOn(&b.addInstallArtifact(ptyTests(b, linux), .{}).step);
}

fn tests(b: *std.Build, target: std.Build.ResolvedTarget) [3]*std.Build.Step.Compile {
    const s = Shared.init(b, target, .safe);
    const core_tests = b.createModule(.{ .root_source_file = b.path("src/core/tests.zig"), .target = target, .optimize = .safe });
    return .{
        b.addTest(.{ .name = "test-core", .root_module = core_tests }),
        b.addTest(.{ .name = "test-input", .root_module = s.input }),
        b.addTest(.{ .name = "test-config", .root_module = s.config }),
    };
}

fn ptyTests(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    return b.addTest(.{ .name = "test-pty", .root_module = b.createModule(.{
        .root_source_file = b.path("src/linux/pty.zig"),
        .target = target,
        .optimize = .safe,
    }) });
}

fn windowsApp(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    // Bindings come from the Windows headers bundled with Zig, so no SDK is needed.
    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/win/win32.h"),
        .target = target,
        .optimize = optimize,
    });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("c", bindings.createModule());
    Shared.init(b, target, optimize).addTo(mod);
    for ([_][]const u8{ "user32", "gdi32", "shell32", "imm32", "dwmapi", "d3d11", "dxgi", "dwrite" }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }

    const shaderc_mod = b.createModule(.{
        .root_source_file = b.path("src/win/shaderc.zig"),
        .target = target,
        .optimize = .safe,
    });
    shaderc_mod.addImport("c", bindings.createModule());
    shaderc_mod.linkSystemLibrary("d3dcompiler_47", .{});
    const shaderc = b.addRunArtifact(b.addExecutable(.{ .name = "shaderc", .root_module = shaderc_mod }));
    mod.addAnonymousImport("vs.cso", .{ .root_source_file = shaderc.addOutputFileArg("vs.cso") });
    mod.addAnonymousImport("ps.cso", .{ .root_source_file = shaderc.addOutputFileArg("ps.cso") });

    const exe = b.addExecutable(.{ .name = "zterm", .root_module = mod });
    exe.subsystem = .windows;
    b.installArtifact(exe);
    b.step("run", "Run zterm").dependOn(&b.addRunArtifact(exe).step);
}
