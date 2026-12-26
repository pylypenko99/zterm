//! Unified Linux renderer backend wrapping `EglGpu` (default OpenGL/EGL),
//! `VulkanGpu` (`--renderer=vulkan`), or `ShmGpu` (`wl_shm` fallback / `--renderer=shm`).
const std = @import("std");
const c = @import("c");
const core = @import("core");
const config = @import("config");
const render = @import("render");
const shm = @import("shm.zig");
const egl = @import("egl.zig");
const vk = @import("vk");

pub const DamageRect = shm.DamageRect;
pub const DrawImage = render.DrawImage;

pub const LinuxGpu = union(enum) {
    shm: shm.ShmGpu,
    egl: egl.EglGpu,
    vulkan: vk.VulkanGpu,

    pub fn init(
        gpa: std.mem.Allocator,
        mode: config.RendererMode,
        wl_dpy: *c.wl_display,
        wl_surf: *c.wl_surface,
        wl_shm: *c.wl_shm,
        w: u32,
        h: u32,
        log_timer: bool,
    ) !LinuxGpu {
        if (mode == .vulkan) {
            if (vk.VulkanGpu.init(gpa, .{ .wayland = .{ .display = wl_dpy, .surface = wl_surf } }, w, h)) |vg| {
                return .{ .vulkan = vg };
            } else |err| {
                std.log.warn("Vulkan backend unavailable ({t}), falling back to OpenGL/EGL", .{err});
            }
        }
        if (mode == .gpu or mode == .auto or mode == .opengl or mode == .vulkan) {
            if (egl.EglGpu.init(gpa, wl_dpy, wl_surf, w, h, log_timer)) |eg| {
                return .{ .egl = eg };
            } else |err| {
                std.log.warn("OpenGL/EGL backend unavailable ({t}), falling back to wl_shm", .{err});
            }
        }
        return .{ .shm = try shm.ShmGpu.init(gpa, wl_shm, w, h, log_timer) };
    }

    pub fn deinit(g: *LinuxGpu) void {
        switch (g.*) {
            .shm => |*s| s.deinit(),
            .egl => |*e| e.deinit(),
            .vulkan => |*v| v.deinit(),
        }
    }

    pub fn isEgl(g: *const LinuxGpu) bool {
        return g.* == .egl;
    }

    pub fn isDirectPresent(g: *const LinuxGpu) bool {
        return g.* == .egl or g.* == .vulkan;
    }

    pub fn frameHash(g: *const LinuxGpu, bg: core.palette.Rgb, back: []const render.Quad, front: []const render.Quad, overlay: []const render.Quad, images: []const DrawImage) u64 {
        return switch (g.*) {
            .egl => |*e| e.frameHash(bg, back, front, overlay, images),
            .vulkan => |*v| v.frameHash(bg, back, front, overlay, images),
            .shm => 0,
        };
    }

    pub fn isUnchanged(g: *const LinuxGpu, fhash: u64) bool {
        return switch (g.*) {
            .egl => |*e| e.isUnchanged(fhash),
            .vulkan => |*v| v.isUnchanged(fhash),
            .shm => false,
        };
    }

    pub fn getWidth(g: *const LinuxGpu) u32 {
        return switch (g.*) {
            .shm => |*s| s.width,
            .egl => |*e| e.width,
            .vulkan => |*v| v.width,
        };
    }

    pub fn getHeight(g: *const LinuxGpu) u32 {
        return switch (g.*) {
            .shm => |*s| s.height,
            .egl => |*e| e.height,
            .vulkan => |*v| v.height,
        };
    }

    pub fn setOpacity(g: *LinuxGpu, opacity: f32, opacity_cells: bool) void {
        switch (g.*) {
            .shm => |*s| s.setOpacity(opacity, opacity_cells),
            .egl => |*e| e.setOpacity(opacity, opacity_cells),
            .vulkan => |*v| v.setOpacity(opacity, opacity_cells),
        }
    }

    pub fn setGammaBlending(g: *LinuxGpu, enabled: bool) void {
        switch (g.*) {
            .shm => |*s| s.setGammaBlending(enabled),
            .egl => |*e| e.setGammaBlending(enabled),
            .vulkan => |*v| v.setGammaBlending(enabled),
        }
    }

    pub fn setTextContrast(g: *LinuxGpu, contrast: f32) void {
        switch (g.*) {
            .shm => |*s| s.setTextContrast(contrast),
            .egl => |*e| e.setTextContrast(contrast),
            .vulkan => |*v| v.setTextContrast(contrast),
        }
    }

    pub fn resize(g: *LinuxGpu, w: u32, h: u32) !void {
        switch (g.*) {
            .shm => |*s| try s.resize(w, h),
            .egl => |*e| try e.resize(w, h),
            .vulkan => |*v| try v.resize(w, h),
        }
    }

    pub fn upload(g: *LinuxGpu, x: u32, y: u32, w: u32, h: u32, rgba: []const u8) void {
        switch (g.*) {
            .shm => |*s| s.upload(x, y, w, h, rgba),
            .egl => |*e| e.upload(x, y, w, h, rgba),
            .vulkan => |*v| v.upload(x, y, w, h, rgba),
        }
    }

    pub fn present(g: *LinuxGpu, bg: core.palette.Rgb, back: []const render.Quad, front: []const render.Quad) !void {
        switch (g.*) {
            .shm => |*s| try s.present(bg, back, front),
            .egl => |*e| try e.present(bg, back, front),
            .vulkan => |*v| try v.present(bg, back, front),
        }
    }

    pub fn presentWithImages(g: *LinuxGpu, bg: core.palette.Rgb, back: []const render.Quad, front: []const render.Quad, overlay: []const render.Quad, images: []const DrawImage) !void {
        switch (g.*) {
            .shm => |*s| try s.presentWithImages(bg, back, front, overlay, images),
            .egl => |*e| try e.presentWithImages(bg, back, front, overlay, images),
            .vulkan => |*v| try v.presentWithImages(bg, back, front, overlay, images),
        }
    }
};
