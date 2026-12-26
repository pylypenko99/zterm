//! Shared Vulkan 1.0 renderer backend (Windows Win32 & Linux Wayland):
//! instanced quad draw calls with dual-source ClearType blending,
//! gamma/contrast tuning, and cached image textures for Kitty Graphics / Sixel.
const std = @import("std");
pub const api = @import("api.zig");
const vk = api;
const render = @import("render");
const Quad = render.Quad;
pub const DrawImage = render.DrawImage;
const Rgb = @import("core").palette.Rgb;
const atlas_size = render.atlas_size;

pub const SurfaceTarget = union(enum) {
    win32: struct { hinstance: ?*anyopaque, hwnd: ?*anyopaque },
    wayland: struct { display: *anyopaque, surface: *anyopaque },
};

const max_frames_in_flight = 2;
const max_img_sets = 64;

const UploadRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    offset: usize,
};

const ImgUpload = struct {
    image: vk.Image,
    w: u32,
    h: u32,
    offset: usize,
};

const VkTexEntry = struct {
    image: vk.Image,
    mem: vk.DeviceMemory,
    view: vk.ImageView,
    desc_set: vk.DescriptorSet,
    gen: u64,
    w: u32,
    h: u32,
    last_use: u64,
};

const FrameData = struct {
    cmd: vk.CommandBuffer = null,
    image_available: vk.Semaphore = .null_handle,
    in_flight: vk.Fence = .null_handle,
    inst_buf: vk.Buffer = .null_handle,
    inst_mem: vk.DeviceMemory = .null_handle,
    inst_mapped: ?[*]u8 = null,
    inst_cap: usize = 0,
    stage_buf: vk.Buffer = .null_handle,
    stage_mem: vk.DeviceMemory = .null_handle,
    stage_mapped: ?[*]u8 = null,
    stage_cap: usize = 0,
};

const ImgPushConstants = extern struct {
    inv_w: f32,
    inv_h: f32,
    dst_x: f32,
    dst_y: f32,
    dst_w: f32,
    dst_h: f32,
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
};

const vert_spv align(4) = @embedFile("shader.vert.spv").*;
const frag_spv align(4) = @embedFile("shader.frag.spv").*;
const img_vert_spv align(4) = @embedFile("img.vert.spv").*;
const img_frag_spv align(4) = @embedFile("img.frag.spv").*;

fn check(res: vk.Result) !void {
    if (res != vk.SUCCESS) {
        std.log.err("Vulkan error: {d}", .{res});
        return error.Vulkan;
    }
}

fn cStrEq(bytes: *const [256]u8, target: [*:0]const u8) bool {
    const a = std.mem.sliceTo(bytes, 0);
    const b = std.mem.span(target);
    return std.mem.eql(u8, a, b);
}

pub const VulkanGpu = struct {
    gpa: std.mem.Allocator,
    target: SurfaceTarget,
    width: u32,
    height: u32,
    opacity: f32 = 1.0,
    opacity_cells: bool = false,
    gamma_blending: bool = false,
    text_contrast: f32 = 1.0,
    last_frame_hash: u64 = 0,
    has_frame_hash: bool = false,

    vk_loader: vk.Loader,
    instance: vk.Instance = null,
    surface: vk.SurfaceKHR = .null_handle,
    phys_dev: vk.PhysicalDevice = null,
    mem_props: vk.PhysicalDeviceMemoryProperties = .{},
    device: vk.Device = null,
    gfx_family: u32 = 0,
    present_family: u32 = 0,
    gfx_queue: vk.Queue = null,
    present_queue: vk.Queue = null,
    has_dual_src: bool = false,

    swapchain: vk.SwapchainKHR = .null_handle,
    swapchain_format: i32 = vk.FORMAT_B8G8R8A8_UNORM,
    swapchain_extent: vk.Extent2D = .{},
    swapchain_images: std.ArrayList(vk.Image) = .empty,
    swapchain_views: std.ArrayList(vk.ImageView) = .empty,
    framebuffers: std.ArrayList(vk.Framebuffer) = .empty,
    render_finished: std.ArrayList(vk.Semaphore) = .empty,

    render_pass: vk.RenderPass = .null_handle,
    desc_set_layout: vk.DescriptorSetLayout = .null_handle,
    desc_pool: vk.DescriptorPool = .null_handle,
    desc_set: vk.DescriptorSet = .null_handle,
    pipe_layout: vk.PipelineLayout = .null_handle,
    pipeline: vk.Pipeline = .null_handle,

    img_sampler: vk.Sampler = .null_handle,
    img_desc_pool: vk.DescriptorPool = .null_handle,
    img_pipe_layout: vk.PipelineLayout = .null_handle,
    img_pipeline: vk.Pipeline = .null_handle,
    img_texs: std.AutoHashMapUnmanaged(u32, VkTexEntry) = .empty,
    frame_seq: u64 = 0,

    atlas_image: vk.Image = .null_handle,
    atlas_mem: vk.DeviceMemory = .null_handle,
    atlas_view: vk.ImageView = .null_handle,
    atlas_sampler: vk.Sampler = .null_handle,
    atlas_layout: i32 = vk.IMAGE_LAYOUT_UNDEFINED,

    cmd_pool: vk.CommandPool = .null_handle,
    frames: [max_frames_in_flight]FrameData = @splat(.{}),
    frame_idx: usize = 0,
    need_recreate: bool = false,

    pending_uploads: std.ArrayList(UploadRect) = .empty,
    pending_pixels: std.ArrayList(u8) = .empty,
    back_scratch: std.ArrayList(Quad) = .empty,

    pub fn init(gpa: std.mem.Allocator, target: SurfaceTarget, width: u32, height: u32) !VulkanGpu {
        var loader = try vk.Loader.load();
        errdefer loader.unload();

        var r: VulkanGpu = .{
            .gpa = gpa,
            .target = target,
            .width = @max(width, 1),
            .height = @max(height, 1),
            .vk_loader = loader,
        };
        errdefer r.destroyObjects();

        try r.createInstance();
        try r.createSurface();
        try r.pickPhysicalDevice();
        try r.createDevice();
        try r.createCommandPool();
        try r.createAtlas();
        try r.createDescriptors();
        if (!try r.createSwapchain(false)) return error.ZeroExtent;
        try r.createRenderPass();
        try r.createPipeline();
        try r.createImagePipeline();
        try r.createFramebuffers();
        try r.createSyncObjects();
        return r;
    }

    pub fn deinit(r: *VulkanGpu) void {
        r.destroyObjects();
        r.vk_loader.unload();
    }

    fn destroyTexEntry(r: *VulkanGpu, e: VkTexEntry) void {
        const l = &r.vk_loader;
        if (e.desc_set != .null_handle and r.img_desc_pool != .null_handle) {
            _ = l.freeDescriptorSets(r.device, r.img_desc_pool, 1, @ptrCast(&e.desc_set));
        }
        if (e.view != .null_handle) l.destroyImageView(r.device, e.view, null);
        if (e.image != .null_handle) l.destroyImage(r.device, e.image, null);
        if (e.mem != .null_handle) l.freeMemory(r.device, e.mem, null);
    }

    fn destroySwapchainResources(r: *VulkanGpu) void {
        const l = &r.vk_loader;
        if (r.device != null) {
            for (r.render_finished.items) |s| if (s != .null_handle) l.destroySemaphore(r.device, s, null);
            for (r.framebuffers.items) |fb| if (fb != .null_handle) l.destroyFramebuffer(r.device, fb, null);
            for (r.swapchain_views.items) |iv| if (iv != .null_handle) l.destroyImageView(r.device, iv, null);
        }
        r.render_finished.clearRetainingCapacity();
        r.framebuffers.clearRetainingCapacity();
        r.swapchain_views.clearRetainingCapacity();
        r.swapchain_images.clearRetainingCapacity();
    }

    fn destroyObjects(r: *VulkanGpu) void {
        const l = &r.vk_loader;
        if (r.device != null) {
            _ = l.deviceWaitIdle(r.device);
            var it = r.img_texs.valueIterator();
            while (it.next()) |e| r.destroyTexEntry(e.*);
            r.img_texs.clearRetainingCapacity();

            for (&r.frames) |*f| {
                if (f.inst_mapped != null and f.inst_mem != .null_handle) l.unmapMemory(r.device, f.inst_mem);
                if (f.inst_buf != .null_handle) l.destroyBuffer(r.device, f.inst_buf, null);
                if (f.inst_mem != .null_handle) l.freeMemory(r.device, f.inst_mem, null);
                if (f.stage_mapped != null and f.stage_mem != .null_handle) l.unmapMemory(r.device, f.stage_mem);
                if (f.stage_buf != .null_handle) l.destroyBuffer(r.device, f.stage_buf, null);
                if (f.stage_mem != .null_handle) l.freeMemory(r.device, f.stage_mem, null);
                if (f.image_available != .null_handle) l.destroySemaphore(r.device, f.image_available, null);
                if (f.in_flight != .null_handle) l.destroyFence(r.device, f.in_flight, null);
                f.* = .{};
            }
            r.destroySwapchainResources();
            if (r.swapchain != .null_handle) {
                l.destroySwapchainKHR(r.device, r.swapchain, null);
                r.swapchain = .null_handle;
            }
            if (r.img_pipeline != .null_handle) l.destroyPipeline(r.device, r.img_pipeline, null);
            if (r.img_pipe_layout != .null_handle) l.destroyPipelineLayout(r.device, r.img_pipe_layout, null);
            if (r.img_desc_pool != .null_handle) l.destroyDescriptorPool(r.device, r.img_desc_pool, null);
            if (r.img_sampler != .null_handle) l.destroySampler(r.device, r.img_sampler, null);
            if (r.pipeline != .null_handle) l.destroyPipeline(r.device, r.pipeline, null);
            if (r.pipe_layout != .null_handle) l.destroyPipelineLayout(r.device, r.pipe_layout, null);
            if (r.render_pass != .null_handle) l.destroyRenderPass(r.device, r.render_pass, null);
            if (r.desc_pool != .null_handle) l.destroyDescriptorPool(r.device, r.desc_pool, null);
            if (r.desc_set_layout != .null_handle) l.destroyDescriptorSetLayout(r.device, r.desc_set_layout, null);
            if (r.atlas_sampler != .null_handle) l.destroySampler(r.device, r.atlas_sampler, null);
            if (r.atlas_view != .null_handle) l.destroyImageView(r.device, r.atlas_view, null);
            if (r.atlas_image != .null_handle) l.destroyImage(r.device, r.atlas_image, null);
            if (r.atlas_mem != .null_handle) l.freeMemory(r.device, r.atlas_mem, null);
            if (r.cmd_pool != .null_handle) l.destroyCommandPool(r.device, r.cmd_pool, null);
            l.destroyDevice(r.device, null);
            r.device = null;
        }
        r.img_texs.deinit(r.gpa);
        r.swapchain_images.deinit(r.gpa);
        r.swapchain_views.deinit(r.gpa);
        r.framebuffers.deinit(r.gpa);
        r.render_finished.deinit(r.gpa);
        r.pending_uploads.deinit(r.gpa);
        r.pending_pixels.deinit(r.gpa);
        r.back_scratch.deinit(r.gpa);
        if (r.instance != null) {
            if (r.surface != .null_handle) {
                l.destroySurfaceKHR(r.instance, r.surface, null);
                r.surface = .null_handle;
            }
            l.destroyInstance(r.instance, null);
            r.instance = null;
        }
    }

    fn createInstance(r: *VulkanGpu) !void {
        const app_info: vk.ApplicationInfo = .{
            .p_application_name = "zterm",
            .application_version = 1,
            .p_engine_name = "zterm",
            .engine_version = 1,
            .api_version = vk.API_VERSION_1_0,
        };
        const wsi_ext: [*:0]const u8 = switch (r.target) {
            .win32 => vk.KHR_WIN32_SURFACE_EXTENSION_NAME,
            .wayland => vk.KHR_WAYLAND_SURFACE_EXTENSION_NAME,
        };
        const exts = [_][*:0]const u8{
            vk.KHR_SURFACE_EXTENSION_NAME,
            wsi_ext,
        };
        const ci: vk.InstanceCreateInfo = .{
            .p_application_info = &app_info,
            .enabled_extension_count = exts.len,
            .pp_enabled_extension_names = &exts,
        };
        try check(r.vk_loader.createInstance(&ci, null, &r.instance));
        try r.vk_loader.loadInstance(r.instance);
    }

    fn createSurface(r: *VulkanGpu) !void {
        switch (r.target) {
            .win32 => |w| {
                const fn_ptr = r.vk_loader.createWin32SurfaceKHR orelse return error.VulkanProcMissing;
                const ci: vk.Win32SurfaceCreateInfoKHR = .{
                    .hinstance = w.hinstance,
                    .hwnd = w.hwnd,
                };
                try check(fn_ptr(r.instance, &ci, null, &r.surface));
            },
            .wayland => |wl| {
                const fn_ptr = r.vk_loader.createWaylandSurfaceKHR orelse return error.VulkanProcMissing;
                const ci: vk.WaylandSurfaceCreateInfoKHR = .{
                    .display = wl.display,
                    .surface = wl.surface,
                };
                try check(fn_ptr(r.instance, &ci, null, &r.surface));
            },
        }
    }

    fn supportsSwapchain(r: *VulkanGpu, pd: vk.PhysicalDevice) !bool {
        var count: u32 = 0;
        try check(r.vk_loader.enumerateDeviceExtensionProperties(pd, null, &count, null));
        if (count == 0) return false;
        const props = try r.gpa.alloc(vk.ExtensionProperties, count);
        defer r.gpa.free(props);
        try check(r.vk_loader.enumerateDeviceExtensionProperties(pd, null, &count, props.ptr));
        for (props) |*p| {
            if (cStrEq(&p.extension_name, vk.KHR_SWAPCHAIN_EXTENSION_NAME)) return true;
        }
        return false;
    }

    fn pickPhysicalDevice(r: *VulkanGpu) !void {
        const l = &r.vk_loader;
        var count: u32 = 0;
        try check(l.enumeratePhysicalDevices(r.instance, &count, null));
        if (count == 0) return error.NoVulkanDevice;
        const devs = try r.gpa.alloc(vk.PhysicalDevice, count);
        defer r.gpa.free(devs);
        try check(l.enumeratePhysicalDevices(r.instance, &count, devs.ptr));

        var best_score: i32 = -1;
        for (devs) |pd| {
            if (!(r.supportsSwapchain(pd) catch false)) continue;

            var q_count: u32 = 0;
            l.getPhysicalDeviceQueueFamilyProperties(pd, &q_count, null);
            if (q_count == 0) continue;
            const q_props = try r.gpa.alloc(vk.QueueFamilyProperties, q_count);
            defer r.gpa.free(q_props);
            l.getPhysicalDeviceQueueFamilyProperties(pd, &q_count, q_props.ptr);

            var gfx: ?u32 = null;
            var pres: ?u32 = null;
            var both: ?u32 = null;
            for (q_props, 0..) |qp, idx| {
                const qi: u32 = @intCast(idx);
                const has_gfx = (qp.queue_flags & vk.QUEUE_GRAPHICS_BIT) != 0;
                var has_pres: vk.Bool32 = 0;
                if (l.getPhysicalDeviceSurfaceSupportKHR(pd, qi, r.surface, &has_pres) != vk.SUCCESS) continue;
                if (has_gfx and gfx == null) gfx = qi;
                if (has_pres != 0 and pres == null) pres = qi;
                if (has_gfx and has_pres != 0 and both == null) both = qi;
            }
            const gf = both orelse gfx orelse continue;
            const pf = both orelse pres orelse continue;

            var fmt_count: u32 = 0;
            if (l.getPhysicalDeviceSurfaceFormatsKHR(pd, r.surface, &fmt_count, null) != vk.SUCCESS or fmt_count == 0) continue;
            var pm_count: u32 = 0;
            if (l.getPhysicalDeviceSurfacePresentModesKHR(pd, r.surface, &pm_count, null) != vk.SUCCESS or pm_count == 0) continue;

            var props: vk.PhysicalDevicePropertiesPrefix = .{};
            l.getPhysicalDeviceProperties(pd, &props);
            const score: i32 = switch (props.device_type) {
                vk.PHYSICAL_DEVICE_TYPE_DISCRETE_GPU => 100,
                vk.PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU => 50,
                vk.PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU => 20,
                vk.PHYSICAL_DEVICE_TYPE_CPU => 10,
                else => 1,
            };
            if (score > best_score) {
                best_score = score;
                r.phys_dev = pd;
                r.gfx_family = gf;
                r.present_family = pf;
            }
        }
        if (r.phys_dev == null) return error.NoSuitableVulkanDevice;
        l.getPhysicalDeviceMemoryProperties(r.phys_dev, &r.mem_props);
        var feats: vk.PhysicalDeviceFeatures = .{};
        l.getPhysicalDeviceFeatures(r.phys_dev, &feats);
        r.has_dual_src = feats.dual_src_blend != 0;
    }

    fn createDevice(r: *VulkanGpu) !void {
        const prio: f32 = 1.0;
        var qcis: [2]vk.DeviceQueueCreateInfo = undefined;
        var q_count: u32 = 1;
        qcis[0] = .{
            .queue_family_index = r.gfx_family,
            .queue_count = 1,
            .p_queue_priorities = @ptrCast(&prio),
        };
        if (r.present_family != r.gfx_family) {
            qcis[1] = .{
                .queue_family_index = r.present_family,
                .queue_count = 1,
                .p_queue_priorities = @ptrCast(&prio),
            };
            q_count = 2;
        }
        const exts = [_][*:0]const u8{vk.KHR_SWAPCHAIN_EXTENSION_NAME};
        var feats: vk.PhysicalDeviceFeatures = .{};
        feats.dual_src_blend = if (r.has_dual_src) vk.TRUE else vk.FALSE;
        const ci: vk.DeviceCreateInfo = .{
            .queue_create_info_count = q_count,
            .p_queue_create_infos = &qcis,
            .enabled_extension_count = exts.len,
            .pp_enabled_extension_names = &exts,
            .p_enabled_features = &feats,
        };
        try check(r.vk_loader.createDevice(r.phys_dev, &ci, null, &r.device));
        try r.vk_loader.loadDevice(r.device);
        r.vk_loader.getDeviceQueue(r.device, r.gfx_family, 0, &r.gfx_queue);
        r.vk_loader.getDeviceQueue(r.device, r.present_family, 0, &r.present_queue);
    }

    fn findMemType(r: *const VulkanGpu, bits: u32, flags: vk.Flags) !u32 {
        var i: u32 = 0;
        while (i < r.mem_props.memory_type_count) : (i += 1) {
            if ((bits & (@as(u32, 1) << @intCast(i))) != 0 and (r.mem_props.memory_types[i].property_flags & flags) == flags) {
                return i;
            }
        }
        return error.NoMemoryType;
    }

    fn createBuffer(r: *VulkanGpu, size: usize, usage: vk.Flags, mem_flags: vk.Flags, out_buf: *vk.Buffer, out_mem: *vk.DeviceMemory, out_map: *?[*]u8) !void {
        const l = &r.vk_loader;
        const bci: vk.BufferCreateInfo = .{
            .size = size,
            .usage = usage,
            .sharing_mode = vk.SHARING_MODE_EXCLUSIVE,
        };
        try check(l.createBuffer(r.device, &bci, null, out_buf));
        errdefer {
            l.destroyBuffer(r.device, out_buf.*, null);
            out_buf.* = .null_handle;
        }
        var req: vk.MemoryRequirements = .{};
        l.getBufferMemoryRequirements(r.device, out_buf.*, &req);
        const mai: vk.MemoryAllocateInfo = .{
            .allocation_size = req.size,
            .memory_type_index = try r.findMemType(req.memory_type_bits, mem_flags),
        };
        try check(l.allocateMemory(r.device, &mai, null, out_mem));
        errdefer {
            l.freeMemory(r.device, out_mem.*, null);
            out_mem.* = .null_handle;
        }
        try check(l.bindBufferMemory(r.device, out_buf.*, out_mem.*, 0));
        var ptr: ?*anyopaque = null;
        try check(l.mapMemory(r.device, out_mem.*, 0, size, 0, &ptr));
        out_map.* = @ptrCast(ptr.?);
    }

    fn createCommandPool(r: *VulkanGpu) !void {
        const ci: vk.CommandPoolCreateInfo = .{
            .flags = vk.COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
            .queue_family_index = r.gfx_family,
        };
        try check(r.vk_loader.createCommandPool(r.device, &ci, null, &r.cmd_pool));
        var cmds: [max_frames_in_flight]vk.CommandBuffer = undefined;
        const ai: vk.CommandBufferAllocateInfo = .{
            .command_pool = r.cmd_pool,
            .level = vk.COMMAND_BUFFER_LEVEL_PRIMARY,
            .command_buffer_count = max_frames_in_flight,
        };
        try check(r.vk_loader.allocateCommandBuffers(r.device, &ai, &cmds));
        for (&r.frames, cmds) |*f, cmd| f.cmd = cmd;
    }

    fn createAtlas(r: *VulkanGpu) !void {
        const l = &r.vk_loader;
        const ici: vk.ImageCreateInfo = .{
            .image_type = vk.IMAGE_TYPE_2D,
            .format = vk.FORMAT_R8G8B8A8_UNORM,
            .extent = .{ .width = atlas_size, .height = atlas_size, .depth = 1 },
            .mip_levels = 1,
            .array_layers = 1,
            .samples = vk.SAMPLE_COUNT_1_BIT,
            .tiling = vk.IMAGE_TILING_OPTIMAL,
            .usage = vk.IMAGE_USAGE_TRANSFER_DST_BIT | vk.IMAGE_USAGE_SAMPLED_BIT,
            .sharing_mode = vk.SHARING_MODE_EXCLUSIVE,
            .initial_layout = vk.IMAGE_LAYOUT_UNDEFINED,
        };
        try check(l.createImage(r.device, &ici, null, &r.atlas_image));
        var req: vk.MemoryRequirements = .{};
        l.getImageMemoryRequirements(r.device, r.atlas_image, &req);
        const mai: vk.MemoryAllocateInfo = .{
            .allocation_size = req.size,
            .memory_type_index = try r.findMemType(req.memory_type_bits, vk.MEMORY_PROPERTY_DEVICE_LOCAL_BIT),
        };
        try check(l.allocateMemory(r.device, &mai, null, &r.atlas_mem));
        try check(l.bindImageMemory(r.device, r.atlas_image, r.atlas_mem, 0));

        const ivci: vk.ImageViewCreateInfo = .{
            .image = r.atlas_image,
            .view_type = vk.IMAGE_VIEW_TYPE_2D,
            .format = vk.FORMAT_R8G8B8A8_UNORM,
        };
        try check(l.createImageView(r.device, &ivci, null, &r.atlas_view));

        const sci: vk.SamplerCreateInfo = .{
            .mag_filter = vk.FILTER_NEAREST,
            .min_filter = vk.FILTER_NEAREST,
            .mipmap_mode = vk.SAMPLER_MIPMAP_MODE_NEAREST,
            .address_mode_u = vk.SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .address_mode_v = vk.SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .address_mode_w = vk.SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        };
        try check(l.createSampler(r.device, &sci, null, &r.atlas_sampler));
    }

    fn createDescriptors(r: *VulkanGpu) !void {
        const l = &r.vk_loader;
        const binding: vk.DescriptorSetLayoutBinding = .{
            .binding = 0,
            .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .descriptor_count = 1,
            .stage_flags = vk.SHADER_STAGE_FRAGMENT_BIT,
        };
        const dslci: vk.DescriptorSetLayoutCreateInfo = .{
            .binding_count = 1,
            .p_bindings = @ptrCast(&binding),
        };
        try check(l.createDescriptorSetLayout(r.device, &dslci, null, &r.desc_set_layout));

        const pool_size: vk.DescriptorPoolSize = .{
            .type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .descriptor_count = 1,
        };
        const dpci: vk.DescriptorPoolCreateInfo = .{
            .max_sets = 1,
            .pool_size_count = 1,
            .p_pool_sizes = @ptrCast(&pool_size),
        };
        try check(l.createDescriptorPool(r.device, &dpci, null, &r.desc_pool));

        const dsai: vk.DescriptorSetAllocateInfo = .{
            .descriptor_pool = r.desc_pool,
            .descriptor_set_count = 1,
            .p_set_layouts = @ptrCast(&r.desc_set_layout),
        };
        try check(l.allocateDescriptorSets(r.device, &dsai, @ptrCast(&r.desc_set)));

        const img_info: vk.DescriptorImageInfo = .{
            .sampler = r.atlas_sampler,
            .image_view = r.atlas_view,
            .image_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        };
        const wds: vk.WriteDescriptorSet = .{
            .dst_set = r.desc_set,
            .dst_binding = 0,
            .descriptor_count = 1,
            .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .p_image_info = @ptrCast(&img_info),
        };
        l.updateDescriptorSets(r.device, 1, @ptrCast(&wds), 0, null);
    }

    fn createSwapchain(r: *VulkanGpu, recreate: bool) !bool {
        const l = &r.vk_loader;
        var caps: vk.SurfaceCapabilitiesKHR = .{};
        try check(l.getPhysicalDeviceSurfaceCapabilitiesKHR(r.phys_dev, r.surface, &caps));

        var extent = caps.current_extent;
        if (extent.width == 0xFFFFFFFF) {
            extent.width = std.math.clamp(r.width, caps.min_image_extent.width, caps.max_image_extent.width);
            extent.height = std.math.clamp(r.height, caps.min_image_extent.height, caps.max_image_extent.height);
        }
        if (extent.width == 0 or extent.height == 0) {
            r.need_recreate = true;
            return false;
        }

        if (recreate) {
            _ = l.deviceWaitIdle(r.device);
        }

        var fmt_count: u32 = 0;
        try check(l.getPhysicalDeviceSurfaceFormatsKHR(r.phys_dev, r.surface, &fmt_count, null));
        const fmts = try r.gpa.alloc(vk.SurfaceFormatKHR, fmt_count);
        defer r.gpa.free(fmts);
        try check(l.getPhysicalDeviceSurfaceFormatsKHR(r.phys_dev, r.surface, &fmt_count, fmts.ptr));

        var chosen_fmt = fmts[0];
        for (fmts) |f| {
            if ((f.format == vk.FORMAT_B8G8R8A8_UNORM or f.format == vk.FORMAT_R8G8B8A8_UNORM) and f.color_space == vk.COLOR_SPACE_SRGB_NONLINEAR_KHR) {
                chosen_fmt = f;
                break;
            }
        }

        var img_count = caps.min_image_count + 1;
        if (caps.max_image_count > 0 and img_count > caps.max_image_count) {
            img_count = caps.max_image_count;
        }

        const prefer_premult = r.target == .wayland and r.opacity < 0.999;
        const comp_alpha: vk.Flags = if (prefer_premult and (caps.supported_composite_alpha & vk.COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR) != 0)
            vk.COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR
        else if ((caps.supported_composite_alpha & vk.COMPOSITE_ALPHA_OPAQUE_BIT_KHR) != 0)
            vk.COMPOSITE_ALPHA_OPAQUE_BIT_KHR
        else if ((caps.supported_composite_alpha & vk.COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR) != 0)
            vk.COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR
        else
            vk.COMPOSITE_ALPHA_OPAQUE_BIT_KHR;

        const qf_indices = [_]u32{ r.gfx_family, r.present_family };
        const sharing_concurrent = r.gfx_family != r.present_family;
        const old_sc = r.swapchain;

        const sci: vk.SwapchainCreateInfoKHR = .{
            .surface = r.surface,
            .min_image_count = img_count,
            .image_format = chosen_fmt.format,
            .image_color_space = chosen_fmt.color_space,
            .image_extent = extent,
            .image_array_layers = 1,
            .image_usage = vk.IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
            .image_sharing_mode = if (sharing_concurrent) vk.SHARING_MODE_CONCURRENT else vk.SHARING_MODE_EXCLUSIVE,
            .queue_family_index_count = if (sharing_concurrent) 2 else 0,
            .p_queue_family_indices = if (sharing_concurrent) &qf_indices else null,
            .pre_transform = caps.current_transform,
            .composite_alpha = comp_alpha,
            .present_mode = vk.PRESENT_MODE_FIFO_KHR,
            .clipped = vk.TRUE,
            .old_swapchain = old_sc,
        };
        var new_sc: vk.SwapchainKHR = .null_handle;
        try check(l.createSwapchainKHR(r.device, &sci, null, &new_sc));
        r.destroySwapchainResources();
        if (old_sc != .null_handle) l.destroySwapchainKHR(r.device, old_sc, null);
        r.swapchain = new_sc;
        r.swapchain_format = chosen_fmt.format;
        r.swapchain_extent = extent;
        r.need_recreate = false;

        var sc_count: u32 = 0;
        try check(l.getSwapchainImagesKHR(r.device, r.swapchain, &sc_count, null));
        try r.swapchain_images.resize(r.gpa, sc_count);
        try check(l.getSwapchainImagesKHR(r.device, r.swapchain, &sc_count, r.swapchain_images.items.ptr));

        try r.swapchain_views.ensureTotalCapacity(r.gpa, sc_count);
        try r.render_finished.ensureTotalCapacity(r.gpa, sc_count);
        for (r.swapchain_images.items) |img| {
            var iv: vk.ImageView = .null_handle;
            const ivci: vk.ImageViewCreateInfo = .{
                .image = img,
                .view_type = vk.IMAGE_VIEW_TYPE_2D,
                .format = r.swapchain_format,
            };
            try check(l.createImageView(r.device, &ivci, null, &iv));
            r.swapchain_views.appendAssumeCapacity(iv);

            var sem: vk.Semaphore = .null_handle;
            const sem_ci: vk.SemaphoreCreateInfo = .{};
            try check(l.createSemaphore(r.device, &sem_ci, null, &sem));
            r.render_finished.appendAssumeCapacity(sem);
        }
        return true;
    }

    fn createRenderPass(r: *VulkanGpu) !void {
        const att: vk.AttachmentDescription = .{
            .format = r.swapchain_format,
            .samples = vk.SAMPLE_COUNT_1_BIT,
            .load_op = vk.ATTACHMENT_LOAD_OP_CLEAR,
            .store_op = vk.ATTACHMENT_STORE_OP_STORE,
            .initial_layout = vk.IMAGE_LAYOUT_UNDEFINED,
            .final_layout = vk.IMAGE_LAYOUT_PRESENT_SRC_KHR,
        };
        const ref: vk.AttachmentReference = .{
            .attachment = 0,
            .layout = vk.IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
        };
        const sub: vk.SubpassDescription = .{
            .pipeline_bind_point = vk.PIPELINE_BIND_POINT_GRAPHICS,
            .color_attachment_count = 1,
            .p_color_attachments = @ptrCast(&ref),
        };
        const dep: vk.SubpassDependency = .{
            .src_subpass = vk.QUEUE_FAMILY_IGNORED,
            .dst_subpass = 0,
            .src_stage_mask = vk.PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .dst_stage_mask = vk.PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .src_access_mask = 0,
            .dst_access_mask = vk.ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        };
        const rpci: vk.RenderPassCreateInfo = .{
            .attachment_count = 1,
            .p_attachments = @ptrCast(&att),
            .subpass_count = 1,
            .p_subpasses = @ptrCast(&sub),
            .dependency_count = 1,
            .p_dependencies = @ptrCast(&dep),
        };
        try check(r.vk_loader.createRenderPass(r.device, &rpci, null, &r.render_pass));
    }

    fn createFramebuffers(r: *VulkanGpu) !void {
        try r.framebuffers.ensureTotalCapacity(r.gpa, r.swapchain_views.items.len);
        for (r.swapchain_views.items) |iv| {
            var fb: vk.Framebuffer = .null_handle;
            const fbci: vk.FramebufferCreateInfo = .{
                .render_pass = r.render_pass,
                .attachment_count = 1,
                .p_attachments = @ptrCast(&iv),
                .width = r.swapchain_extent.width,
                .height = r.swapchain_extent.height,
                .layers = 1,
            };
            try check(r.vk_loader.createFramebuffer(r.device, &fbci, null, &fb));
            r.framebuffers.appendAssumeCapacity(fb);
        }
    }

    fn createPipeline(r: *VulkanGpu) !void {
        const l = &r.vk_loader;
        const pcr: vk.PushConstantRange = .{
            .stage_flags = vk.SHADER_STAGE_VERTEX_BIT | vk.SHADER_STAGE_FRAGMENT_BIT,
            .offset = 0,
            .size = 16,
        };
        const plci: vk.PipelineLayoutCreateInfo = .{
            .set_layout_count = 1,
            .p_set_layouts = @ptrCast(&r.desc_set_layout),
            .push_constant_range_count = 1,
            .p_push_constant_ranges = @ptrCast(&pcr),
        };
        try check(l.createPipelineLayout(r.device, &plci, null, &r.pipe_layout));

        const vs_words: [*]const u32 = @ptrCast(@alignCast(&vert_spv));
        const fs_words: [*]const u32 = @ptrCast(@alignCast(&frag_spv));
        var vs_mod: vk.ShaderModule = .null_handle;
        try check(l.createShaderModule(r.device, &.{ .code_size = vert_spv.len, .p_code = vs_words }, null, &vs_mod));
        defer l.destroyShaderModule(r.device, vs_mod, null);
        var fs_mod: vk.ShaderModule = .null_handle;
        try check(l.createShaderModule(r.device, &.{ .code_size = frag_spv.len, .p_code = fs_words }, null, &fs_mod));
        defer l.destroyShaderModule(r.device, fs_mod, null);

        const dual_val: u32 = if (r.has_dual_src) 1 else 0;
        const spec_entry: vk.SpecializationMapEntry = .{
            .constant_id = 0,
            .offset = 0,
            .size = @sizeOf(u32),
        };
        const spec_info: vk.SpecializationInfo = .{
            .map_entry_count = 1,
            .p_map_entries = @ptrCast(&spec_entry),
            .data_size = @sizeOf(u32),
            .p_data = &dual_val,
        };

        const stages = [_]vk.PipelineShaderStageCreateInfo{
            .{ .stage = vk.SHADER_STAGE_VERTEX_BIT, .module = vs_mod, .p_name = "main" },
            .{ .stage = vk.SHADER_STAGE_FRAGMENT_BIT, .module = fs_mod, .p_name = "main", .p_specialization_info = &spec_info },
        };

        const binding: vk.VertexInputBindingDescription = .{
            .binding = 0,
            .stride = @sizeOf(Quad),
            .input_rate = vk.VERTEX_INPUT_RATE_INSTANCE,
        };
        const attrs = [_]vk.VertexInputAttributeDescription{
            .{ .location = 0, .binding = 0, .format = vk.FORMAT_R16G16_SINT, .offset = 0 },
            .{ .location = 1, .binding = 0, .format = vk.FORMAT_R16G16_UINT, .offset = 4 },
            .{ .location = 2, .binding = 0, .format = vk.FORMAT_R16G16_UINT, .offset = 8 },
            .{ .location = 3, .binding = 0, .format = vk.FORMAT_R16G16_UINT, .offset = 12 },
            .{ .location = 4, .binding = 0, .format = vk.FORMAT_R8G8B8A8_UNORM, .offset = 16 },
        };
        const vis: vk.PipelineVertexInputStateCreateInfo = .{
            .vertex_binding_description_count = 1,
            .p_vertex_binding_descriptions = @ptrCast(&binding),
            .vertex_attribute_description_count = attrs.len,
            .p_vertex_attribute_descriptions = &attrs,
        };
        const ias: vk.PipelineInputAssemblyStateCreateInfo = .{
            .topology = vk.PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP,
        };
        const vps: vk.PipelineViewportStateCreateInfo = .{
            .viewport_count = 1,
            .scissor_count = 1,
        };
        const ras: vk.PipelineRasterizationStateCreateInfo = .{
            .polygon_mode = vk.POLYGON_MODE_FILL,
            .cull_mode = vk.CULL_MODE_NONE,
            .front_face = vk.FRONT_FACE_COUNTER_CLOCKWISE,
            .line_width = 1.0,
        };
        const ms: vk.PipelineMultisampleStateCreateInfo = .{
            .rasterization_samples = vk.SAMPLE_COUNT_1_BIT,
        };
        const blend_att: vk.PipelineColorBlendAttachmentState = if (r.has_dual_src) .{
            .blend_enable = vk.TRUE,
            .src_color_blend_factor = vk.BLEND_FACTOR_SRC1_COLOR,
            .dst_color_blend_factor = vk.BLEND_FACTOR_ONE_MINUS_SRC1_COLOR,
            .color_blend_op = vk.BLEND_OP_ADD,
            .src_alpha_blend_factor = vk.BLEND_FACTOR_ONE,
            .dst_alpha_blend_factor = vk.BLEND_FACTOR_ZERO,
            .alpha_blend_op = vk.BLEND_OP_ADD,
            .color_write_mask = vk.COLOR_COMPONENT_ALL,
        } else .{
            .blend_enable = vk.TRUE,
            .src_color_blend_factor = vk.BLEND_FACTOR_SRC_ALPHA,
            .dst_color_blend_factor = vk.BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .color_blend_op = vk.BLEND_OP_ADD,
            .src_alpha_blend_factor = vk.BLEND_FACTOR_ONE,
            .dst_alpha_blend_factor = vk.BLEND_FACTOR_ZERO,
            .alpha_blend_op = vk.BLEND_OP_ADD,
            .color_write_mask = vk.COLOR_COMPONENT_ALL,
        };
        const cbs: vk.PipelineColorBlendStateCreateInfo = .{
            .attachment_count = 1,
            .p_attachments = @ptrCast(&blend_att),
        };
        const dyn_states = [_]i32{ vk.DYNAMIC_STATE_VIEWPORT, vk.DYNAMIC_STATE_SCISSOR };
        const dyn: vk.PipelineDynamicStateCreateInfo = .{
            .dynamic_state_count = dyn_states.len,
            .p_dynamic_states = &dyn_states,
        };
        const gpci: vk.GraphicsPipelineCreateInfo = .{
            .stage_count = stages.len,
            .p_stages = &stages,
            .p_vertex_input_state = &vis,
            .p_input_assembly_state = &ias,
            .p_viewport_state = &vps,
            .p_rasterization_state = &ras,
            .p_multisample_state = &ms,
            .p_color_blend_state = &cbs,
            .p_dynamic_state = &dyn,
            .layout = r.pipe_layout,
            .render_pass = r.render_pass,
            .subpass = 0,
        };
        try check(l.createGraphicsPipelines(r.device, 0, 1, @ptrCast(&gpci), null, @ptrCast(&r.pipeline)));
    }

    fn createImagePipeline(r: *VulkanGpu) !void {
        const l = &r.vk_loader;
        const sci: vk.SamplerCreateInfo = .{
            .mag_filter = vk.FILTER_LINEAR,
            .min_filter = vk.FILTER_LINEAR,
            .mipmap_mode = vk.SAMPLER_MIPMAP_MODE_NEAREST,
            .address_mode_u = vk.SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .address_mode_v = vk.SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .address_mode_w = vk.SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        };
        try check(l.createSampler(r.device, &sci, null, &r.img_sampler));

        const pool_size: vk.DescriptorPoolSize = .{
            .type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .descriptor_count = max_img_sets,
        };
        const dpci: vk.DescriptorPoolCreateInfo = .{
            .flags = vk.DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT,
            .max_sets = max_img_sets,
            .pool_size_count = 1,
            .p_pool_sizes = @ptrCast(&pool_size),
        };
        try check(l.createDescriptorPool(r.device, &dpci, null, &r.img_desc_pool));

        const pcr: vk.PushConstantRange = .{
            .stage_flags = vk.SHADER_STAGE_VERTEX_BIT,
            .offset = 0,
            .size = @sizeOf(ImgPushConstants),
        };
        const plci: vk.PipelineLayoutCreateInfo = .{
            .set_layout_count = 1,
            .p_set_layouts = @ptrCast(&r.desc_set_layout),
            .push_constant_range_count = 1,
            .p_push_constant_ranges = @ptrCast(&pcr),
        };
        try check(l.createPipelineLayout(r.device, &plci, null, &r.img_pipe_layout));

        const vs_words: [*]const u32 = @ptrCast(@alignCast(&img_vert_spv));
        const fs_words: [*]const u32 = @ptrCast(@alignCast(&img_frag_spv));
        var vs_mod: vk.ShaderModule = .null_handle;
        try check(l.createShaderModule(r.device, &.{ .code_size = img_vert_spv.len, .p_code = vs_words }, null, &vs_mod));
        defer l.destroyShaderModule(r.device, vs_mod, null);
        var fs_mod: vk.ShaderModule = .null_handle;
        try check(l.createShaderModule(r.device, &.{ .code_size = img_frag_spv.len, .p_code = fs_words }, null, &fs_mod));
        defer l.destroyShaderModule(r.device, fs_mod, null);

        const stages = [_]vk.PipelineShaderStageCreateInfo{
            .{ .stage = vk.SHADER_STAGE_VERTEX_BIT, .module = vs_mod, .p_name = "main" },
            .{ .stage = vk.SHADER_STAGE_FRAGMENT_BIT, .module = fs_mod, .p_name = "main" },
        };
        const vis: vk.PipelineVertexInputStateCreateInfo = .{};
        const ias: vk.PipelineInputAssemblyStateCreateInfo = .{ .topology = vk.PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP };
        const vps: vk.PipelineViewportStateCreateInfo = .{ .viewport_count = 1, .scissor_count = 1 };
        const ras: vk.PipelineRasterizationStateCreateInfo = .{
            .polygon_mode = vk.POLYGON_MODE_FILL,
            .cull_mode = vk.CULL_MODE_NONE,
            .front_face = vk.FRONT_FACE_COUNTER_CLOCKWISE,
            .line_width = 1.0,
        };
        const ms: vk.PipelineMultisampleStateCreateInfo = .{ .rasterization_samples = vk.SAMPLE_COUNT_1_BIT };
        const blend_att: vk.PipelineColorBlendAttachmentState = .{
            .blend_enable = vk.TRUE,
            .src_color_blend_factor = vk.BLEND_FACTOR_SRC_ALPHA,
            .dst_color_blend_factor = vk.BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .color_blend_op = vk.BLEND_OP_ADD,
            .src_alpha_blend_factor = vk.BLEND_FACTOR_ONE,
            .dst_alpha_blend_factor = vk.BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .alpha_blend_op = vk.BLEND_OP_ADD,
            .color_write_mask = vk.COLOR_COMPONENT_ALL,
        };
        const cbs: vk.PipelineColorBlendStateCreateInfo = .{
            .attachment_count = 1,
            .p_attachments = @ptrCast(&blend_att),
        };
        const dyn_states = [_]i32{ vk.DYNAMIC_STATE_VIEWPORT, vk.DYNAMIC_STATE_SCISSOR };
        const dyn: vk.PipelineDynamicStateCreateInfo = .{
            .dynamic_state_count = dyn_states.len,
            .p_dynamic_states = &dyn_states,
        };
        const gpci: vk.GraphicsPipelineCreateInfo = .{
            .stage_count = stages.len,
            .p_stages = &stages,
            .p_vertex_input_state = &vis,
            .p_input_assembly_state = &ias,
            .p_viewport_state = &vps,
            .p_rasterization_state = &ras,
            .p_multisample_state = &ms,
            .p_color_blend_state = &cbs,
            .p_dynamic_state = &dyn,
            .layout = r.img_pipe_layout,
            .render_pass = r.render_pass,
            .subpass = 0,
        };
        try check(l.createGraphicsPipelines(r.device, 0, 1, @ptrCast(&gpci), null, @ptrCast(&r.img_pipeline)));
    }

    fn createSyncObjects(r: *VulkanGpu) !void {
        const l = &r.vk_loader;
        for (&r.frames) |*f| {
            const sem_ci: vk.SemaphoreCreateInfo = .{};
            try check(l.createSemaphore(r.device, &sem_ci, null, &f.image_available));
            const fence_ci: vk.FenceCreateInfo = .{ .flags = vk.FENCE_CREATE_SIGNALED_BIT };
            try check(l.createFence(r.device, &fence_ci, null, &f.in_flight));
        }
    }

    fn createTexEntry(r: *VulkanGpu, w: u32, h: u32, gen: u64) !VkTexEntry {
        const l = &r.vk_loader;
        var e: VkTexEntry = .{
            .image = .null_handle,
            .mem = .null_handle,
            .view = .null_handle,
            .desc_set = .null_handle,
            .gen = gen,
            .w = w,
            .h = h,
            .last_use = r.frame_seq,
        };
        errdefer r.destroyTexEntry(e);

        const ici: vk.ImageCreateInfo = .{
            .image_type = vk.IMAGE_TYPE_2D,
            .format = vk.FORMAT_R8G8B8A8_UNORM,
            .extent = .{ .width = w, .height = h, .depth = 1 },
            .mip_levels = 1,
            .array_layers = 1,
            .samples = vk.SAMPLE_COUNT_1_BIT,
            .tiling = vk.IMAGE_TILING_OPTIMAL,
            .usage = vk.IMAGE_USAGE_TRANSFER_DST_BIT | vk.IMAGE_USAGE_SAMPLED_BIT,
            .sharing_mode = vk.SHARING_MODE_EXCLUSIVE,
            .initial_layout = vk.IMAGE_LAYOUT_UNDEFINED,
        };
        try check(l.createImage(r.device, &ici, null, &e.image));
        var req: vk.MemoryRequirements = .{};
        l.getImageMemoryRequirements(r.device, e.image, &req);
        const mai: vk.MemoryAllocateInfo = .{
            .allocation_size = req.size,
            .memory_type_index = try r.findMemType(req.memory_type_bits, vk.MEMORY_PROPERTY_DEVICE_LOCAL_BIT),
        };
        try check(l.allocateMemory(r.device, &mai, null, &e.mem));
        try check(l.bindImageMemory(r.device, e.image, e.mem, 0));

        const ivci: vk.ImageViewCreateInfo = .{
            .image = e.image,
            .view_type = vk.IMAGE_VIEW_TYPE_2D,
            .format = vk.FORMAT_R8G8B8A8_UNORM,
        };
        try check(l.createImageView(r.device, &ivci, null, &e.view));

        const dsai: vk.DescriptorSetAllocateInfo = .{
            .descriptor_pool = r.img_desc_pool,
            .descriptor_set_count = 1,
            .p_set_layouts = @ptrCast(&r.desc_set_layout),
        };
        try check(l.allocateDescriptorSets(r.device, &dsai, @ptrCast(&e.desc_set)));

        const img_info: vk.DescriptorImageInfo = .{
            .sampler = r.img_sampler,
            .image_view = e.view,
            .image_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        };
        const wds: vk.WriteDescriptorSet = .{
            .dst_set = e.desc_set,
            .dst_binding = 0,
            .descriptor_count = 1,
            .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .p_image_info = @ptrCast(&img_info),
        };
        l.updateDescriptorSets(r.device, 1, @ptrCast(&wds), 0, null);
        return e;
    }

    fn recreateSwapchain(r: *VulkanGpu) !bool {
        if (!try r.createSwapchain(true)) return false;
        try r.createFramebuffers();
        return true;
    }

    pub fn resize(r: *VulkanGpu, width: u32, height: u32) !void {
        r.width = @max(width, 1);
        r.height = @max(height, 1);
        r.need_recreate = true;
    }

    pub fn upload(r: *VulkanGpu, x: u32, y: u32, w: u32, h: u32, rgba: []const u8) void {
        if (w == 0 or h == 0) return;
        const need = @as(usize, w) * @as(usize, h) * 4;
        if (rgba.len < need) return;
        const off = r.pending_pixels.items.len;
        r.pending_pixels.appendSlice(r.gpa, rgba[0..need]) catch return;
        r.pending_uploads.append(r.gpa, .{ .x = x, .y = y, .w = w, .h = h, .offset = off }) catch {
            r.pending_pixels.shrinkRetainingCapacity(off);
        };
    }

    fn drawImageCmd(r: *VulkanGpu, cmd: vk.CommandBuffer, im: DrawImage) void {
        if (im.dst_w <= 0 or im.dst_h <= 0 or im.img_w == 0 or im.img_h == 0) return;
        const entry = r.img_texs.getPtr(im.id) orelse return;
        const sw: f32 = @floatFromInt(if (im.src_w > 0) im.src_w else im.img_w -| im.src_x);
        const sh: f32 = @floatFromInt(if (im.src_h > 0) im.src_h else im.img_h -| im.src_y);
        const tu0: f32 = @as(f32, @floatFromInt(im.src_x)) / @as(f32, @floatFromInt(im.img_w));
        const tv0: f32 = @as(f32, @floatFromInt(im.src_y)) / @as(f32, @floatFromInt(im.img_h));
        const pc: ImgPushConstants = .{
            .inv_w = 1.0 / @as(f32, @floatFromInt(r.swapchain_extent.width)),
            .inv_h = 1.0 / @as(f32, @floatFromInt(r.swapchain_extent.height)),
            .dst_x = @floatFromInt(im.dst_x),
            .dst_y = @floatFromInt(im.dst_y),
            .dst_w = @floatFromInt(im.dst_w),
            .dst_h = @floatFromInt(im.dst_h),
            .u0 = tu0,
            .v0 = tv0,
            .u1 = tu0 + sw / @as(f32, @floatFromInt(im.img_w)),
            .v1 = tv0 + sh / @as(f32, @floatFromInt(im.img_h)),
        };
        r.vk_loader.cmdBindDescriptorSets(cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.img_pipe_layout, 0, 1, @ptrCast(&entry.desc_set), 0, null);
        r.vk_loader.cmdPushConstants(cmd, r.img_pipe_layout, vk.SHADER_STAGE_VERTEX_BIT, 0, @sizeOf(ImgPushConstants), &pc);
        r.vk_loader.cmdDraw(cmd, 4, 1, 0, 0);
    }

    pub fn setOpacity(r: *VulkanGpu, opacity: f32, opacity_cells: bool) void {
        r.opacity = opacity;
        r.opacity_cells = opacity_cells;
        r.has_frame_hash = false;
    }

    pub fn setGammaBlending(r: *VulkanGpu, enabled: bool) void {
        r.gamma_blending = enabled;
        r.has_frame_hash = false;
    }

    pub fn setTextContrast(r: *VulkanGpu, contrast: f32) void {
        r.text_contrast = std.math.clamp(contrast, 0.1, 4.0);
        r.has_frame_hash = false;
    }

    pub fn frameHash(r: *const VulkanGpu, bg: Rgb, back: []const Quad, front: []const Quad, overlay: []const Quad, images: []const DrawImage) u64 {
        var h = std.hash.Wyhash.init(0x517cc1b727220a95);
        h.update(&.{ bg.r, bg.g, bg.b, @intFromBool(r.opacity_cells), @intFromBool(r.gamma_blending) });
        h.update(std.mem.asBytes(&r.opacity));
        h.update(std.mem.asBytes(&r.text_contrast));
        h.update(std.mem.asBytes(&r.width));
        h.update(std.mem.asBytes(&r.height));
        h.update(std.mem.sliceAsBytes(back));
        h.update(std.mem.sliceAsBytes(front));
        h.update(std.mem.sliceAsBytes(overlay));
        for (images) |im| {
            h.update(std.mem.asBytes(&im.id));
            h.update(std.mem.asBytes(&im.gen));
            h.update(std.mem.asBytes(&im.dst_x));
            h.update(std.mem.asBytes(&im.dst_y));
            h.update(std.mem.asBytes(&im.dst_w));
            h.update(std.mem.asBytes(&im.dst_h));
            h.update(std.mem.asBytes(&im.src_x));
            h.update(std.mem.asBytes(&im.src_y));
            h.update(std.mem.asBytes(&im.src_w));
            h.update(std.mem.asBytes(&im.src_h));
            h.update(std.mem.asBytes(&im.z_index));
        }
        return h.final();
    }

    pub fn isUnchanged(r: *const VulkanGpu, fhash: u64) bool {
        return r.has_frame_hash and r.last_frame_hash == fhash;
    }

    pub fn present(r: *VulkanGpu, bg: Rgb, back: []const Quad, front: []const Quad) !void {
        return r.presentWithImages(bg, back, front, &.{}, &.{});
    }

    pub fn presentWithImages(r: *VulkanGpu, bg: Rgb, back: []const Quad, front: []const Quad, overlay: []const Quad, images: []const DrawImage) !void {
        r.last_frame_hash = r.frameHash(bg, back, front, overlay, images);
        r.has_frame_hash = true;
        const l = &r.vk_loader;
        r.frame_seq +%= 1;
        if (r.need_recreate) {
            if (!try r.recreateSwapchain()) return;
        }
        const f = &r.frames[r.frame_idx];
        try check(l.waitForFences(r.device, 1, @ptrCast(&f.in_flight), vk.TRUE, ~@as(u64, 0)));

        var img_idx: u32 = 0;
        const acq = l.acquireNextImageKHR(r.device, r.swapchain, ~@as(u64, 0), f.image_available, .null_handle, &img_idx);
        if (acq == vk.ERROR_OUT_OF_DATE_KHR) {
            r.need_recreate = true;
            _ = try r.recreateSwapchain();
            return;
        } else if (acq == vk.SUBOPTIMAL_KHR) {
            r.need_recreate = true;
        } else {
            try check(acq);
        }

        try check(l.resetFences(r.device, 1, @ptrCast(&f.in_flight)));

        var eff_back = back;
        if (r.opacity_cells and r.opacity < 0.999 and back.len > 0) {
            r.back_scratch.clearRetainingCapacity();
            try r.back_scratch.ensureTotalCapacity(r.gpa, back.len);
            const op_u8: u8 = @intFromFloat(@round(r.opacity * 255.0));
            for (back) |q| {
                var mq = q;
                if (mq.kind == .solid) {
                    mq.color[3] = @intCast((@as(u16, mq.color[3]) * @as(u16, op_u8)) / 255);
                }
                r.back_scratch.appendAssumeCapacity(mq);
            }
            eff_back = r.back_scratch.items;
        }

        // Prepare any new or updated Kitty/Sixel image textures.
        var img_uploads: std.ArrayList(ImgUpload) = .empty;
        defer img_uploads.deinit(r.gpa);
        var stage_extra: std.ArrayList(u8) = .empty;
        defer stage_extra.deinit(r.gpa);
        var waited_idle = false;

        if (images.len > 0) {
            const atlas_base = r.pending_pixels.items.len;
            for (images) |im| {
                if (im.dst_w <= 0 or im.dst_h <= 0 or im.img_w == 0 or im.img_h == 0) continue;
                const need = @as(usize, im.img_w) * @as(usize, im.img_h) * 4;
                if (im.rgba.len < need) continue;

                if (r.img_texs.getPtr(im.id)) |existing| {
                    existing.last_use = r.frame_seq;
                    if (existing.gen == im.gen and existing.w == im.img_w and existing.h == im.img_h) continue;
                    if (!waited_idle) {
                        _ = l.deviceWaitIdle(r.device);
                        waited_idle = true;
                    }
                    const old = existing.*;
                    r.destroyTexEntry(old);
                    const fresh = try r.createTexEntry(im.img_w, im.img_h, im.gen);
                    existing.* = fresh;
                    const off = atlas_base + stage_extra.items.len;
                    try stage_extra.appendSlice(r.gpa, im.rgba[0..need]);
                    try img_uploads.append(r.gpa, .{ .image = fresh.image, .w = im.img_w, .h = im.img_h, .offset = off });
                } else {
                    if (r.img_texs.count() >= max_img_sets) {
                        var oldest_key: ?u32 = null;
                        var oldest_use: u64 = std.math.maxInt(u64);
                        var it = r.img_texs.iterator();
                        while (it.next()) |kv| {
                            if (kv.value_ptr.last_use < r.frame_seq and kv.value_ptr.last_use < oldest_use) {
                                oldest_use = kv.value_ptr.last_use;
                                oldest_key = kv.key_ptr.*;
                            }
                        }
                        if (oldest_key) |ok| {
                            if (!waited_idle) {
                                _ = l.deviceWaitIdle(r.device);
                                waited_idle = true;
                            }
                            if (r.img_texs.fetchRemove(ok)) |rm| r.destroyTexEntry(rm.value);
                        } else {
                            continue;
                        }
                    }
                    const fresh = r.createTexEntry(im.img_w, im.img_h, im.gen) catch continue;
                    r.img_texs.put(r.gpa, im.id, fresh) catch {
                        r.destroyTexEntry(fresh);
                        continue;
                    };
                    const off = atlas_base + stage_extra.items.len;
                    try stage_extra.appendSlice(r.gpa, im.rgba[0..need]);
                    try img_uploads.append(r.gpa, .{ .image = fresh.image, .w = im.img_w, .h = im.img_h, .offset = off });
                }
            }
        }

        const n = eff_back.len + front.len + overlay.len;
        if (n > f.inst_cap) {
            if (f.inst_mapped != null and f.inst_mem != .null_handle) l.unmapMemory(r.device, f.inst_mem);
            if (f.inst_buf != .null_handle) l.destroyBuffer(r.device, f.inst_buf, null);
            if (f.inst_mem != .null_handle) l.freeMemory(r.device, f.inst_mem, null);
            f.inst_mapped = null;
            f.inst_buf = .null_handle;
            f.inst_mem = .null_handle;
            f.inst_cap = 0;
            const cap = try std.math.ceilPowerOfTwo(usize, @max(n, 4096));
            try r.createBuffer(
                cap * @sizeOf(Quad),
                vk.BUFFER_USAGE_VERTEX_BUFFER_BIT,
                vk.MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.MEMORY_PROPERTY_HOST_COHERENT_BIT,
                &f.inst_buf,
                &f.inst_mem,
                &f.inst_mapped,
            );
            f.inst_cap = cap;
        }
        if (n > 0) {
            const dst = f.inst_mapped.?;
            const a = std.mem.sliceAsBytes(eff_back);
            const b = std.mem.sliceAsBytes(front);
            const ov = std.mem.sliceAsBytes(overlay);
            if (a.len > 0) @memcpy(dst[0..a.len], a);
            if (b.len > 0) @memcpy(dst[a.len..][0..b.len], b);
            if (ov.len > 0) @memcpy(dst[a.len + b.len ..][0..ov.len], ov);
        }

        try check(l.resetCommandBuffer(f.cmd, 0));
        const cbbi: vk.CommandBufferBeginInfo = .{ .flags = vk.COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
        try check(l.beginCommandBuffer(f.cmd, &cbbi));

        const total_stage = r.pending_pixels.items.len + stage_extra.items.len;
        if (total_stage > 0) {
            if (total_stage > f.stage_cap) {
                if (f.stage_mapped != null and f.stage_mem != .null_handle) l.unmapMemory(r.device, f.stage_mem);
                if (f.stage_buf != .null_handle) l.destroyBuffer(r.device, f.stage_buf, null);
                if (f.stage_mem != .null_handle) l.freeMemory(r.device, f.stage_mem, null);
                f.stage_mapped = null;
                f.stage_buf = .null_handle;
                f.stage_mem = .null_handle;
                f.stage_cap = 0;
                const cap = try std.math.ceilPowerOfTwo(usize, @max(total_stage, 65536));
                try r.createBuffer(
                    cap,
                    vk.BUFFER_USAGE_TRANSFER_SRC_BIT,
                    vk.MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.MEMORY_PROPERTY_HOST_COHERENT_BIT,
                    &f.stage_buf,
                    &f.stage_mem,
                    &f.stage_mapped,
                );
                f.stage_cap = cap;
            }
            const atlas_px = r.pending_pixels.items;
            if (atlas_px.len > 0) @memcpy(f.stage_mapped.?[0..atlas_px.len], atlas_px);
            if (stage_extra.items.len > 0) @memcpy(f.stage_mapped.?[atlas_px.len..][0..stage_extra.items.len], stage_extra.items);
        }

        if (r.pending_uploads.items.len > 0) {
            const to_dst: vk.ImageMemoryBarrier = .{
                .src_access_mask = if (r.atlas_layout == vk.IMAGE_LAYOUT_UNDEFINED) 0 else vk.ACCESS_SHADER_READ_BIT,
                .dst_access_mask = vk.ACCESS_TRANSFER_WRITE_BIT,
                .old_layout = r.atlas_layout,
                .new_layout = vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                .image = r.atlas_image,
            };
            const src_stage = if (r.atlas_layout == vk.IMAGE_LAYOUT_UNDEFINED) vk.PIPELINE_STAGE_TOP_OF_PIPE_BIT else vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
            l.cmdPipelineBarrier(f.cmd, src_stage, vk.PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, @ptrCast(&to_dst));

            var copies = try r.gpa.alloc(vk.BufferImageCopy, r.pending_uploads.items.len);
            defer r.gpa.free(copies);
            for (r.pending_uploads.items, 0..) |u, i| {
                copies[i] = .{
                    .buffer_offset = u.offset,
                    .image_offset = .{ .x = @intCast(u.x), .y = @intCast(u.y), .z = 0 },
                    .image_extent = .{ .width = u.w, .height = u.h, .depth = 1 },
                };
            }
            l.cmdCopyBufferToImage(f.cmd, f.stage_buf, r.atlas_image, vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, @intCast(copies.len), copies.ptr);

            const to_read: vk.ImageMemoryBarrier = .{
                .src_access_mask = vk.ACCESS_TRANSFER_WRITE_BIT,
                .dst_access_mask = vk.ACCESS_SHADER_READ_BIT,
                .old_layout = vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                .new_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                .image = r.atlas_image,
            };
            l.cmdPipelineBarrier(f.cmd, vk.PIPELINE_STAGE_TRANSFER_BIT, vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0, null, 0, null, 1, @ptrCast(&to_read));
            r.atlas_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
            r.pending_uploads.clearRetainingCapacity();
            r.pending_pixels.clearRetainingCapacity();
        } else if (r.atlas_layout == vk.IMAGE_LAYOUT_UNDEFINED) {
            const to_read: vk.ImageMemoryBarrier = .{
                .src_access_mask = 0,
                .dst_access_mask = vk.ACCESS_SHADER_READ_BIT,
                .old_layout = vk.IMAGE_LAYOUT_UNDEFINED,
                .new_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                .image = r.atlas_image,
            };
            l.cmdPipelineBarrier(f.cmd, vk.PIPELINE_STAGE_TOP_OF_PIPE_BIT, vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0, null, 0, null, 1, @ptrCast(&to_read));
            r.atlas_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        }

        for (img_uploads.items) |iu| {
            const to_dst: vk.ImageMemoryBarrier = .{
                .src_access_mask = 0,
                .dst_access_mask = vk.ACCESS_TRANSFER_WRITE_BIT,
                .old_layout = vk.IMAGE_LAYOUT_UNDEFINED,
                .new_layout = vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                .image = iu.image,
            };
            l.cmdPipelineBarrier(f.cmd, vk.PIPELINE_STAGE_TOP_OF_PIPE_BIT, vk.PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, @ptrCast(&to_dst));
            const bic: vk.BufferImageCopy = .{
                .buffer_offset = iu.offset,
                .image_offset = .{ .x = 0, .y = 0, .z = 0 },
                .image_extent = .{ .width = iu.w, .height = iu.h, .depth = 1 },
            };
            l.cmdCopyBufferToImage(f.cmd, f.stage_buf, iu.image, vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, @ptrCast(&bic));
            const to_read: vk.ImageMemoryBarrier = .{
                .src_access_mask = vk.ACCESS_TRANSFER_WRITE_BIT,
                .dst_access_mask = vk.ACCESS_SHADER_READ_BIT,
                .old_layout = vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                .new_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                .image = iu.image,
            };
            l.cmdPipelineBarrier(f.cmd, vk.PIPELINE_STAGE_TRANSFER_BIT, vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0, null, 0, null, 1, @ptrCast(&to_read));
        }

        const clear: vk.ClearValue = .{ .color = .{
            @as(f32, @floatFromInt(bg.r)) / 255.0,
            @as(f32, @floatFromInt(bg.g)) / 255.0,
            @as(f32, @floatFromInt(bg.b)) / 255.0,
            r.opacity,
        } };
        const rpbi: vk.RenderPassBeginInfo = .{
            .render_pass = r.render_pass,
            .framebuffer = r.framebuffers.items[img_idx],
            .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = r.swapchain_extent },
            .clear_value_count = 1,
            .p_clear_values = @ptrCast(&clear),
        };
        l.cmdBeginRenderPass(f.cmd, &rpbi, vk.SUBPASS_CONTENTS_INLINE);

        const vp: vk.Viewport = .{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(r.swapchain_extent.width),
            .height = @floatFromInt(r.swapchain_extent.height),
            .min_depth = 0,
            .max_depth = 1,
        };
        const sc: vk.Rect2D = .{ .offset = .{ .x = 0, .y = 0 }, .extent = r.swapchain_extent };
        l.cmdSetViewport(f.cmd, 0, 1, @ptrCast(&vp));
        l.cmdSetScissor(f.cmd, 0, 1, @ptrCast(&sc));

        const inv = [4]f32{
            1.0 / @as(f32, @floatFromInt(r.swapchain_extent.width)),
            1.0 / @as(f32, @floatFromInt(r.swapchain_extent.height)),
            if (r.gamma_blending) 1.0 else 0.0,
            r.text_contrast,
        };
        const pc_stages = vk.SHADER_STAGE_VERTEX_BIT | vk.SHADER_STAGE_FRAGMENT_BIT;
        const off: vk.DeviceSize = 0;

        if (images.len == 0) {
            if (n > 0) {
                l.cmdBindPipeline(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.pipeline);
                l.cmdBindDescriptorSets(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.pipe_layout, 0, 1, @ptrCast(&r.desc_set), 0, null);
                l.cmdPushConstants(f.cmd, r.pipe_layout, pc_stages, 0, 16, &inv);
                l.cmdBindVertexBuffers(f.cmd, 0, 1, @ptrCast(&f.inst_buf), @ptrCast(&off));
                l.cmdDraw(f.cmd, 4, @intCast(n), 0, 0);
            }
        } else {
            if (eff_back.len > 0) {
                l.cmdBindPipeline(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.pipeline);
                l.cmdBindDescriptorSets(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.pipe_layout, 0, 1, @ptrCast(&r.desc_set), 0, null);
                l.cmdPushConstants(f.cmd, r.pipe_layout, pc_stages, 0, 16, &inv);
                l.cmdBindVertexBuffers(f.cmd, 0, 1, @ptrCast(&f.inst_buf), @ptrCast(&off));
                l.cmdDraw(f.cmd, 4, @intCast(eff_back.len), 0, 0);
            }
            var has_below = false;
            for (images) |im| if (im.z_index < 0) {
                has_below = true;
                break;
            };
            if (has_below) {
                l.cmdBindPipeline(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.img_pipeline);
                for (images) |im| if (im.z_index < 0) r.drawImageCmd(f.cmd, im);
            }
            if (front.len > 0) {
                l.cmdBindPipeline(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.pipeline);
                l.cmdBindDescriptorSets(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.pipe_layout, 0, 1, @ptrCast(&r.desc_set), 0, null);
                l.cmdPushConstants(f.cmd, r.pipe_layout, pc_stages, 0, 16, &inv);
                l.cmdBindVertexBuffers(f.cmd, 0, 1, @ptrCast(&f.inst_buf), @ptrCast(&off));
                l.cmdDraw(f.cmd, 4, @intCast(front.len), 0, @intCast(eff_back.len));
            }
            var has_above = false;
            for (images) |im| if (im.z_index >= 0) {
                has_above = true;
                break;
            };
            if (has_above) {
                l.cmdBindPipeline(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.img_pipeline);
                for (images) |im| if (im.z_index >= 0) r.drawImageCmd(f.cmd, im);
            }
            if (overlay.len > 0) {
                l.cmdBindPipeline(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.pipeline);
                l.cmdBindDescriptorSets(f.cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, r.pipe_layout, 0, 1, @ptrCast(&r.desc_set), 0, null);
                l.cmdPushConstants(f.cmd, r.pipe_layout, pc_stages, 0, 16, &inv);
                l.cmdBindVertexBuffers(f.cmd, 0, 1, @ptrCast(&f.inst_buf), @ptrCast(&off));
                l.cmdDraw(f.cmd, 4, @intCast(overlay.len), 0, @intCast(eff_back.len + front.len));
            }
        }

        l.cmdEndRenderPass(f.cmd);
        try check(l.endCommandBuffer(f.cmd));

        const wait_stage: vk.Flags = vk.PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
        const done_sem = r.render_finished.items[img_idx];
        const si: vk.SubmitInfo = .{
            .wait_semaphore_count = 1,
            .p_wait_semaphores = @ptrCast(&f.image_available),
            .p_wait_dst_stage_mask = @ptrCast(&wait_stage),
            .command_buffer_count = 1,
            .p_command_buffers = @ptrCast(&f.cmd),
            .signal_semaphore_count = 1,
            .p_signal_semaphores = @ptrCast(&done_sem),
        };
        try check(l.queueSubmit(r.gfx_queue, 1, @ptrCast(&si), f.in_flight));

        const pi: vk.PresentInfoKHR = .{
            .wait_semaphore_count = 1,
            .p_wait_semaphores = @ptrCast(&done_sem),
            .swapchain_count = 1,
            .p_swapchains = @ptrCast(&r.swapchain),
            .p_image_indices = @ptrCast(&img_idx),
        };
        const pres = l.queuePresentKHR(r.present_queue, &pi);
        if (pres == vk.ERROR_OUT_OF_DATE_KHR or pres == vk.SUBOPTIMAL_KHR) {
            r.need_recreate = true;
        } else {
            try check(pres);
        }
        r.frame_idx = (r.frame_idx + 1) % max_frames_in_flight;
    }
};

test "Vulkan frame hash tracks changes to the source crop alone" {
    const gpu: VulkanGpu = .{
        .gpa = std.testing.allocator,
        .target = undefined,
        .vk_loader = undefined,
        .width = 8,
        .height = 8,
    };
    const bg: Rgb = .{ .r = 0, .g = 0, .b = 0 };
    const image: DrawImage = .{
        .id = 1,
        .gen = 1,
        .dst_x = 0,
        .dst_y = 0,
        .dst_w = 8,
        .dst_h = 8,
        .src_x = 0,
        .src_y = 0,
        .src_w = 4,
        .src_h = 4,
        .img_w = 8,
        .img_h = 8,
        .rgba = &.{},
    };
    const original = gpu.frameHash(bg, &.{}, &.{}, &.{}, &.{image});
    inline for (.{ "src_x", "src_y", "src_w", "src_h" }) |field| {
        var changed = image;
        @field(changed, field) += 1;
        try std.testing.expect(gpu.frameHash(bg, &.{}, &.{}, &.{}, &.{changed}) != original);
    }
}
