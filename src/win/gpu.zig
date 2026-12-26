//! Unified Windows renderer backend wrapping Vulkan (default) or OpenGL 3.3 Core.
const std = @import("std");
const c = @import("c");
const config = @import("config");
const render = @import("render");
const vulkan = @import("vulkan.zig");
const opengl = @import("opengl.zig");
const Quad = render.Quad;
const Rgb = @import("core").palette.Rgb;

pub const Gpu = union(enum) {
    vulkan: vulkan.VulkanGpu,
    opengl: opengl.OpenGlGpu,

    pub fn init(gpa: std.mem.Allocator, mode: config.RendererMode, hwnd: c.HWND, width: u32, height: u32) !Gpu {
        switch (mode) {
            .vulkan => return .{ .vulkan = try vulkan.VulkanGpu.init(gpa, hwnd, width, height) },
            .opengl => return .{ .opengl = try opengl.OpenGlGpu.init(gpa, hwnd, width, height) },
            .auto, .gpu, .shm => {
                if (vulkan.VulkanGpu.init(gpa, hwnd, width, height)) |vk_gpu| {
                    return .{ .vulkan = vk_gpu };
                } else |err| {
                    std.log.warn("Vulkan backend unavailable ({t}), falling back to OpenGL 3.3 Core", .{err});
                    return .{ .opengl = try opengl.OpenGlGpu.init(gpa, hwnd, width, height) };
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

    pub fn setOpacity(g: *Gpu, opacity: f32) void {
        switch (g.*) {
            .vulkan => |*v| v.opacity = opacity,
            .opengl => |*o| o.opacity = opacity,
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
        switch (g.*) {
            .vulkan => |*v| try v.present(bg, back, front),
            .opengl => |*o| try o.present(bg, back, front),
        }
    }
};
