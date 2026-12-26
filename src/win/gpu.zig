//! Unified Windows renderer backend wrapping OpenGL 3.3 Core (default) or Vulkan.
const std = @import("std");
const c = @import("c");
const config = @import("config");
const render = @import("render");
const vulkan = @import("vulkan.zig");
const opengl = @import("opengl.zig");
const Quad = render.Quad;
const Rgb = @import("core").palette.Rgb;

pub const DrawImage = struct {
    id: u32,
    gen: u64,
    dst_x: i32,
    dst_y: i32,
    dst_w: i32,
    dst_h: i32,
    src_x: u32,
    src_y: u32,
    src_w: u32,
    src_h: u32,
    img_w: u32,
    img_h: u32,
    rgba: []const u8,
    z_index: i32 = 0,
};

pub const Gpu = union(enum) {
    vulkan: vulkan.VulkanGpu,
    opengl: opengl.OpenGlGpu,

    pub fn init(gpa: std.mem.Allocator, mode: config.RendererMode, hwnd: c.HWND, width: u32, height: u32) !Gpu {
        switch (mode) {
            .vulkan => return .{ .vulkan = try vulkan.VulkanGpu.init(gpa, hwnd, width, height) },
            .opengl, .auto, .gpu, .shm => {
                if (opengl.OpenGlGpu.init(gpa, hwnd, width, height)) |gl_gpu| {
                    return .{ .opengl = gl_gpu };
                } else |err| {
                    std.log.warn("OpenGL 3.3 Core backend unavailable ({t}), falling back to Vulkan", .{err});
                    return .{ .vulkan = try vulkan.VulkanGpu.init(gpa, hwnd, width, height) };
                }
            },
        }
    }

    pub fn deinit(g: *Gpu) void {
        switch (g.*) {
            .vulkan => |*v| v.deinit(),
            .opengl => |*o| o.deinit(),
        }
    }

    pub fn backendName(g: *const Gpu) []const u8 {
        return switch (g.*) {
            .vulkan => "vulkan",
            .opengl => "opengl",
        };
    }

    pub fn getWidth(g: *const Gpu) u32 {
        return switch (g.*) {
            .vulkan => |*v| v.width,
            .opengl => |*o| o.width,
        };
    }

    pub fn getHeight(g: *const Gpu) u32 {
        return switch (g.*) {
            .vulkan => |*v| v.height,
            .opengl => |*o| o.height,
        };
    }

    pub fn setOpacity(g: *Gpu, opacity: f32, opacity_cells: bool) void {
        switch (g.*) {
            .vulkan => |*v| {
                v.opacity = opacity;
                v.opacity_cells = opacity_cells;
            },
            .opengl => |*o| {
                o.opacity = opacity;
                o.opacity_cells = opacity_cells;
            },
        }
    }

    pub fn setGammaBlending(g: *Gpu, enabled: bool) void {
        switch (g.*) {
            .vulkan => |*v| v.gamma_blending = enabled,
            .opengl => |*o| o.gamma_blending = enabled,
        }
    }

    pub fn setTextContrast(g: *Gpu, contrast: f32) void {
        switch (g.*) {
            .vulkan => |*v| v.text_contrast = std.math.clamp(contrast, 0.1, 4.0),
            .opengl => |*o| o.text_contrast = std.math.clamp(contrast, 0.1, 4.0),
        }
    }

    pub fn resize(g: *Gpu, width: u32, height: u32) !void {
        switch (g.*) {
            .vulkan => |*v| try v.resize(width, height),
            .opengl => |*o| try o.resize(width, height),
        }
    }

    pub fn upload(g: *Gpu, x: u32, y: u32, w: u32, h: u32, rgba: []const u8) void {
        switch (g.*) {
            .vulkan => |*v| v.upload(x, y, w, h, rgba),
            .opengl => |*o| o.upload(x, y, w, h, rgba),
        }
    }

    pub fn present(g: *Gpu, bg: Rgb, back: []const Quad, front: []const Quad) !void {
        return g.presentWithImages(bg, back, front, &.{});
    }

    pub fn presentWithImages(g: *Gpu, bg: Rgb, back: []const Quad, front: []const Quad, images: []const DrawImage) !void {
        switch (g.*) {
            .vulkan => |*v| try v.presentWithImages(bg, back, front, images),
            .opengl => |*o| try o.presentWithImages(bg, back, front, images),
        }
    }
};
