//! Self-contained Vulkan 1.0 + WSI (Win32 & Wayland) bindings and dynamic loader.
//! Avoids any build-time dependency on Vulkan SDK headers or import libs.
const std = @import("std");
const builtin = @import("builtin");

pub const VKAPI: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

const Win32Dyn = struct {
    extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(hModule: ?*anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(hLibModule: ?*anyopaque) callconv(.winapi) i32;
};

const PosixDyn = struct {
    extern "c" fn dlopen(filename: ?[*:0]const u8, flags: c_int) ?*anyopaque;
    extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
    extern "c" fn dlclose(handle: ?*anyopaque) c_int;
    const RTLD_NOW: c_int = 2;
};

pub const Bool32 = u32;
pub const Flags = u32;
pub const DeviceSize = u64;
pub const Result = i32;

pub const TRUE: Bool32 = 1;
pub const FALSE: Bool32 = 0;

pub const SUCCESS: Result = 0;
pub const SUBOPTIMAL_KHR: Result = 1000001003;
pub const ERROR_OUT_OF_DATE_KHR: Result = -1000001004;

pub const WHOLE_SIZE: DeviceSize = ~@as(u64, 0);
pub const QUEUE_FAMILY_IGNORED: u32 = ~@as(u32, 0);

pub const KHR_SURFACE_EXTENSION_NAME: [*:0]const u8 = "VK_KHR_surface";
pub const KHR_WIN32_SURFACE_EXTENSION_NAME: [*:0]const u8 = "VK_KHR_win32_surface";
pub const KHR_WAYLAND_SURFACE_EXTENSION_NAME: [*:0]const u8 = "VK_KHR_wayland_surface";
pub const KHR_SWAPCHAIN_EXTENSION_NAME: [*:0]const u8 = "VK_KHR_swapchain";

pub const API_VERSION_1_0: u32 = (1 << 22);

// Dispatchable handles
pub const Instance = ?*opaque {};
pub const PhysicalDevice = ?*opaque {};
pub const Device = ?*opaque {};
pub const Queue = ?*opaque {};
pub const CommandBuffer = ?*opaque {};

// Non-dispatchable handles
pub const SurfaceKHR = enum(u64) { null_handle = 0, _ };
pub const SwapchainKHR = enum(u64) { null_handle = 0, _ };
pub const Image = enum(u64) { null_handle = 0, _ };
pub const ImageView = enum(u64) { null_handle = 0, _ };
pub const Buffer = enum(u64) { null_handle = 0, _ };
pub const DeviceMemory = enum(u64) { null_handle = 0, _ };
pub const ShaderModule = enum(u64) { null_handle = 0, _ };
pub const PipelineLayout = enum(u64) { null_handle = 0, _ };
pub const Pipeline = enum(u64) { null_handle = 0, _ };
pub const RenderPass = enum(u64) { null_handle = 0, _ };
pub const Framebuffer = enum(u64) { null_handle = 0, _ };
pub const DescriptorSetLayout = enum(u64) { null_handle = 0, _ };
pub const DescriptorPool = enum(u64) { null_handle = 0, _ };
pub const DescriptorSet = enum(u64) { null_handle = 0, _ };
pub const Sampler = enum(u64) { null_handle = 0, _ };
pub const CommandPool = enum(u64) { null_handle = 0, _ };
pub const Fence = enum(u64) { null_handle = 0, _ };
pub const Semaphore = enum(u64) { null_handle = 0, _ };

// Structure types
pub const STRUCTURE_TYPE_APPLICATION_INFO: i32 = 0;
pub const STRUCTURE_TYPE_INSTANCE_CREATE_INFO: i32 = 1;
pub const STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO: i32 = 2;
pub const STRUCTURE_TYPE_DEVICE_CREATE_INFO: i32 = 3;
pub const STRUCTURE_TYPE_SUBMIT_INFO: i32 = 4;
pub const STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO: i32 = 5;
pub const STRUCTURE_TYPE_FENCE_CREATE_INFO: i32 = 8;
pub const STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO: i32 = 9;
pub const STRUCTURE_TYPE_BUFFER_CREATE_INFO: i32 = 12;
pub const STRUCTURE_TYPE_IMAGE_CREATE_INFO: i32 = 14;
pub const STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO: i32 = 15;
pub const STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO: i32 = 16;
pub const STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO: i32 = 18;
pub const STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO: i32 = 19;
pub const STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO: i32 = 20;
pub const STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO: i32 = 22;
pub const STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO: i32 = 23;
pub const STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO: i32 = 24;
pub const STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO: i32 = 26;
pub const STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO: i32 = 27;
pub const STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO: i32 = 28;
pub const STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO: i32 = 30;
pub const STRUCTURE_TYPE_SAMPLER_CREATE_INFO: i32 = 31;
pub const STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO: i32 = 32;
pub const STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO: i32 = 33;
pub const STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO: i32 = 34;
pub const STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET: i32 = 35;
pub const STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO: i32 = 37;
pub const STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO: i32 = 38;
pub const STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO: i32 = 39;
pub const STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO: i32 = 40;
pub const STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO: i32 = 42;
pub const STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO: i32 = 43;
pub const STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER: i32 = 45;
pub const STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR: i32 = 1000001000;
pub const STRUCTURE_TYPE_PRESENT_INFO_KHR: i32 = 1000001001;
pub const STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR: i32 = 1000006000;
pub const STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR: i32 = 1000009000;

// Formats
pub const FORMAT_UNDEFINED: i32 = 0;
pub const FORMAT_R8G8B8A8_UNORM: i32 = 37;
pub const FORMAT_B8G8R8A8_UNORM: i32 = 44;
pub const FORMAT_R16G16_UINT: i32 = 81;
pub const FORMAT_R16G16_SINT: i32 = 82;

// Color spaces & present modes
pub const COLOR_SPACE_SRGB_NONLINEAR_KHR: i32 = 0;
pub const PRESENT_MODE_IMMEDIATE_KHR: i32 = 0;
pub const PRESENT_MODE_MAILBOX_KHR: i32 = 1;
pub const PRESENT_MODE_FIFO_KHR: i32 = 2;

// Composite alpha
pub const COMPOSITE_ALPHA_OPAQUE_BIT_KHR: Flags = 0x01;
pub const COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR: Flags = 0x02;

// Blend factors & ops
pub const BLEND_FACTOR_ZERO: i32 = 0;
pub const BLEND_FACTOR_ONE: i32 = 1;
pub const BLEND_FACTOR_SRC_ALPHA: i32 = 6;
pub const BLEND_FACTOR_ONE_MINUS_SRC_ALPHA: i32 = 7;
pub const BLEND_FACTOR_SRC1_COLOR: i32 = 15;
pub const BLEND_FACTOR_ONE_MINUS_SRC1_COLOR: i32 = 16;
pub const BLEND_OP_ADD: i32 = 0;

pub const COLOR_COMPONENT_R_BIT: Flags = 0x01;
pub const COLOR_COMPONENT_G_BIT: Flags = 0x02;
pub const COLOR_COMPONENT_B_BIT: Flags = 0x04;
pub const COLOR_COMPONENT_A_BIT: Flags = 0x08;
pub const COLOR_COMPONENT_ALL: Flags = 0x0f;

// Image layouts & types & usages
pub const IMAGE_TYPE_2D: i32 = 1;
pub const IMAGE_TILING_OPTIMAL: i32 = 0;
pub const IMAGE_VIEW_TYPE_2D: i32 = 1;
pub const IMAGE_ASPECT_COLOR_BIT: Flags = 0x01;

pub const IMAGE_LAYOUT_UNDEFINED: i32 = 0;
pub const IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL: i32 = 2;
pub const IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL: i32 = 5;
pub const IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL: i32 = 7;
pub const IMAGE_LAYOUT_PRESENT_SRC_KHR: i32 = 1000001002;

pub const IMAGE_USAGE_TRANSFER_DST_BIT: Flags = 0x02;
pub const IMAGE_USAGE_SAMPLED_BIT: Flags = 0x04;
pub const IMAGE_USAGE_COLOR_ATTACHMENT_BIT: Flags = 0x10;

pub const BUFFER_USAGE_TRANSFER_SRC_BIT: Flags = 0x01;
pub const BUFFER_USAGE_VERTEX_BUFFER_BIT: Flags = 0x80;

pub const MEMORY_PROPERTY_DEVICE_LOCAL_BIT: Flags = 0x01;
pub const MEMORY_PROPERTY_HOST_VISIBLE_BIT: Flags = 0x02;
pub const MEMORY_PROPERTY_HOST_COHERENT_BIT: Flags = 0x04;

pub const SHARING_MODE_EXCLUSIVE: i32 = 0;
pub const SHARING_MODE_CONCURRENT: i32 = 1;
pub const QUEUE_GRAPHICS_BIT: Flags = 0x01;
pub const SAMPLE_COUNT_1_BIT: Flags = 0x01;

pub const SHADER_STAGE_VERTEX_BIT: Flags = 0x01;
pub const SHADER_STAGE_FRAGMENT_BIT: Flags = 0x10;

pub const PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP: i32 = 4;
pub const VERTEX_INPUT_RATE_INSTANCE: i32 = 1;
pub const POLYGON_MODE_FILL: i32 = 0;
pub const CULL_MODE_NONE: Flags = 0;
pub const FRONT_FACE_COUNTER_CLOCKWISE: i32 = 0;

pub const DYNAMIC_STATE_VIEWPORT: i32 = 0;
pub const DYNAMIC_STATE_SCISSOR: i32 = 1;

pub const ATTACHMENT_LOAD_OP_CLEAR: i32 = 1;
pub const ATTACHMENT_STORE_OP_STORE: i32 = 0;
pub const ATTACHMENT_LOAD_OP_DONT_CARE: i32 = 2;
pub const ATTACHMENT_STORE_OP_DONT_CARE: i32 = 1;

pub const PIPELINE_BIND_POINT_GRAPHICS: i32 = 0;
pub const SUBPASS_CONTENTS_INLINE: i32 = 0;
pub const DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER: i32 = 1;

pub const FILTER_NEAREST: i32 = 0;
pub const FILTER_LINEAR: i32 = 1;
pub const SAMPLER_MIPMAP_MODE_NEAREST: i32 = 0;
pub const SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE: i32 = 2;
pub const BORDER_COLOR_FLOAT_TRANSPARENT_BLACK: i32 = 0;

pub const DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT: Flags = 0x01;

pub const COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT: Flags = 0x02;
pub const COMMAND_BUFFER_LEVEL_PRIMARY: i32 = 0;
pub const COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT: Flags = 0x01;
pub const FENCE_CREATE_SIGNALED_BIT: Flags = 0x01;

pub const PIPELINE_STAGE_TOP_OF_PIPE_BIT: Flags = 0x0001;
pub const PIPELINE_STAGE_FRAGMENT_SHADER_BIT: Flags = 0x0080;
pub const PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT: Flags = 0x0400;
pub const PIPELINE_STAGE_TRANSFER_BIT: Flags = 0x1000;

pub const ACCESS_SHADER_READ_BIT: Flags = 0x0020;
pub const ACCESS_COLOR_ATTACHMENT_WRITE_BIT: Flags = 0x0100;
pub const ACCESS_TRANSFER_WRITE_BIT: Flags = 0x1000;

pub const PHYSICAL_DEVICE_TYPE_OTHER: i32 = 0;
pub const PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: i32 = 1;
pub const PHYSICAL_DEVICE_TYPE_DISCRETE_GPU: i32 = 2;
pub const PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU: i32 = 3;
pub const PHYSICAL_DEVICE_TYPE_CPU: i32 = 4;

// Structs
pub const Offset2D = extern struct { x: i32 = 0, y: i32 = 0 };
pub const Extent2D = extern struct { width: u32 = 0, height: u32 = 0 };
pub const Rect2D = extern struct { offset: Offset2D = .{}, extent: Extent2D = .{} };
pub const Offset3D = extern struct { x: i32 = 0, y: i32 = 0, z: i32 = 0 };
pub const Extent3D = extern struct { width: u32 = 0, height: u32 = 0, depth: u32 = 1 };

pub const Viewport = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    min_depth: f32 = 0,
    max_depth: f32 = 1,
};

pub const ApplicationInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_APPLICATION_INFO,
    p_next: ?*const anyopaque = null,
    p_application_name: ?[*:0]const u8 = null,
    application_version: u32 = 0,
    p_engine_name: ?[*:0]const u8 = null,
    engine_version: u32 = 0,
    api_version: u32 = API_VERSION_1_0,
};

pub const InstanceCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    p_application_info: ?*const ApplicationInfo = null,
    enabled_layer_count: u32 = 0,
    pp_enabled_layer_names: ?[*]const [*:0]const u8 = null,
    enabled_extension_count: u32 = 0,
    pp_enabled_extension_names: ?[*]const [*:0]const u8 = null,
};

pub const Win32SurfaceCreateInfoKHR = extern struct {
    s_type: i32 = STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    hinstance: ?*anyopaque = null,
    hwnd: ?*anyopaque = null,
};

pub const WaylandSurfaceCreateInfoKHR = extern struct {
    s_type: i32 = STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    display: *anyopaque,
    surface: *anyopaque,
};

pub const ExtensionProperties = extern struct {
    extension_name: [256]u8 = @splat(0),
    spec_version: u32 = 0,
};

pub const QueueFamilyProperties = extern struct {
    queue_flags: Flags = 0,
    queue_count: u32 = 0,
    timestamp_valid_bits: u32 = 0,
    min_image_transfer_granularity: Extent3D = .{},
};

pub const MemoryType = extern struct {
    property_flags: Flags = 0,
    heap_index: u32 = 0,
};

pub const MemoryHeap = extern struct {
    size: DeviceSize = 0,
    flags: Flags = 0,
};

pub const PhysicalDeviceMemoryProperties = extern struct {
    memory_type_count: u32 = 0,
    memory_types: [32]MemoryType = @splat(.{}),
    memory_heap_count: u32 = 0,
    memory_heaps: [16]MemoryHeap = @splat(.{}),
};

pub const PhysicalDeviceFeatures = extern struct {
    robust_buffer_access: Bool32 = 0,
    full_draw_index_uint32: Bool32 = 0,
    image_cube_array: Bool32 = 0,
    independent_blend: Bool32 = 0,
    geometry_shader: Bool32 = 0,
    tessellation_shader: Bool32 = 0,
    sample_rate_shading: Bool32 = 0,
    dual_src_blend: Bool32 = 0,
    logic_op: Bool32 = 0,
    multi_draw_indirect: Bool32 = 0,
    draw_indirect_first_instance: Bool32 = 0,
    depth_clamp: Bool32 = 0,
    depth_bias_clamp: Bool32 = 0,
    fill_mode_non_solid: Bool32 = 0,
    depth_bounds: Bool32 = 0,
    wide_lines: Bool32 = 0,
    large_points: Bool32 = 0,
    alpha_to_one: Bool32 = 0,
    multi_viewport: Bool32 = 0,
    sampler_anisotropy: Bool32 = 0,
    texture_compression_etc2: Bool32 = 0,
    texture_compression_astc_ldr: Bool32 = 0,
    texture_compression_bc: Bool32 = 0,
    occlusion_query_precise: Bool32 = 0,
    pipeline_statistics_query: Bool32 = 0,
    vertex_pipeline_stores_and_atomics: Bool32 = 0,
    fragment_stores_and_atomics: Bool32 = 0,
    shader_tessellation_and_geometry_point_size: Bool32 = 0,
    shader_image_gather_extended: Bool32 = 0,
    shader_storage_image_extended_formats: Bool32 = 0,
    shader_storage_image_multisample: Bool32 = 0,
    shader_storage_image_read_without_format: Bool32 = 0,
    shader_storage_image_write_without_format: Bool32 = 0,
    shader_uniform_buffer_array_dynamic_indexing: Bool32 = 0,
    shader_sampled_image_array_dynamic_indexing: Bool32 = 0,
    shader_storage_buffer_array_dynamic_indexing: Bool32 = 0,
    shader_storage_image_array_dynamic_indexing: Bool32 = 0,
    shader_clip_distance: Bool32 = 0,
    shader_cull_distance: Bool32 = 0,
    shader_float64: Bool32 = 0,
    shader_int64: Bool32 = 0,
    shader_int16: Bool32 = 0,
    shader_resource_residency: Bool32 = 0,
    shader_resource_min_lod: Bool32 = 0,
    sparse_binding: Bool32 = 0,
    sparse_residency_buffer: Bool32 = 0,
    sparse_residency_image2d: Bool32 = 0,
    sparse_residency_image3d: Bool32 = 0,
    sparse_residency2_samples: Bool32 = 0,
    sparse_residency4_samples: Bool32 = 0,
    sparse_residency8_samples: Bool32 = 0,
    sparse_residency16_samples: Bool32 = 0,
    sparse_residency_aliased: Bool32 = 0,
    variable_multisample_rate: Bool32 = 0,
    inherited_queries: Bool32 = 0,
};

pub const PhysicalDevicePropertiesPrefix = extern struct {
    api_version: u32 = 0,
    driver_version: u32 = 0,
    vendor_id: u32 = 0,
    device_id: u32 = 0,
    device_type: i32 = 0,
    device_name: [256]u8 = @splat(0),
    pipeline_cache_uuid: [16]u8 = @splat(0),
    // Trailing VkPhysicalDeviceLimits + VkPhysicalDeviceSparseProperties padded generously.
    rest: [1024]u8 = @splat(0),
};

pub const DeviceQueueCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    queue_family_index: u32 = 0,
    queue_count: u32 = 0,
    p_queue_priorities: [*]const f32,
};

pub const DeviceCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_DEVICE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    queue_create_info_count: u32 = 0,
    p_queue_create_infos: [*]const DeviceQueueCreateInfo,
    enabled_layer_count: u32 = 0,
    pp_enabled_layer_names: ?[*]const [*:0]const u8 = null,
    enabled_extension_count: u32 = 0,
    pp_enabled_extension_names: ?[*]const [*:0]const u8 = null,
    p_enabled_features: ?*const PhysicalDeviceFeatures = null,
};

pub const SurfaceCapabilitiesKHR = extern struct {
    min_image_count: u32 = 0,
    max_image_count: u32 = 0,
    current_extent: Extent2D = .{},
    min_image_extent: Extent2D = .{},
    max_image_extent: Extent2D = .{},
    max_image_array_layers: u32 = 0,
    supported_transforms: Flags = 0,
    current_transform: Flags = 0,
    supported_composite_alpha: Flags = 0,
    supported_usage_flags: Flags = 0,
};

pub const SurfaceFormatKHR = extern struct {
    format: i32 = 0,
    color_space: i32 = 0,
};

pub const SwapchainCreateInfoKHR = extern struct {
    s_type: i32 = STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    surface: SurfaceKHR = .null_handle,
    min_image_count: u32 = 0,
    image_format: i32 = 0,
    image_color_space: i32 = 0,
    image_extent: Extent2D = .{},
    image_array_layers: u32 = 1,
    image_usage: Flags = 0,
    image_sharing_mode: i32 = SHARING_MODE_EXCLUSIVE,
    queue_family_index_count: u32 = 0,
    p_queue_family_indices: ?[*]const u32 = null,
    pre_transform: Flags = 0,
    composite_alpha: Flags = COMPOSITE_ALPHA_OPAQUE_BIT_KHR,
    present_mode: i32 = PRESENT_MODE_FIFO_KHR,
    clipped: Bool32 = TRUE,
    old_swapchain: SwapchainKHR = .null_handle,
};

pub const ComponentMapping = extern struct {
    r: i32 = 0,
    g: i32 = 0,
    b: i32 = 0,
    a: i32 = 0,
};

pub const ImageSubresourceRange = extern struct {
    aspect_mask: Flags = IMAGE_ASPECT_COLOR_BIT,
    base_mip_level: u32 = 0,
    level_count: u32 = 1,
    base_array_layer: u32 = 0,
    layer_count: u32 = 1,
};

pub const ImageViewCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    image: Image = .null_handle,
    view_type: i32 = IMAGE_VIEW_TYPE_2D,
    format: i32 = 0,
    components: ComponentMapping = .{},
    subresource_range: ImageSubresourceRange = .{},
};

pub const AttachmentDescription = extern struct {
    flags: Flags = 0,
    format: i32 = 0,
    samples: Flags = SAMPLE_COUNT_1_BIT,
    load_op: i32 = ATTACHMENT_LOAD_OP_CLEAR,
    store_op: i32 = ATTACHMENT_STORE_OP_STORE,
    stencil_load_op: i32 = ATTACHMENT_LOAD_OP_DONT_CARE,
    stencil_store_op: i32 = ATTACHMENT_STORE_OP_DONT_CARE,
    initial_layout: i32 = IMAGE_LAYOUT_UNDEFINED,
    final_layout: i32 = IMAGE_LAYOUT_PRESENT_SRC_KHR,
};

pub const AttachmentReference = extern struct {
    attachment: u32 = 0,
    layout: i32 = IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
};

pub const SubpassDescription = extern struct {
    flags: Flags = 0,
    pipeline_bind_point: i32 = PIPELINE_BIND_POINT_GRAPHICS,
    input_attachment_count: u32 = 0,
    p_input_attachments: ?[*]const AttachmentReference = null,
    color_attachment_count: u32 = 0,
    p_color_attachments: ?[*]const AttachmentReference = null,
    p_resolve_attachments: ?[*]const AttachmentReference = null,
    p_depth_stencil_attachment: ?*const AttachmentReference = null,
    preserve_attachment_count: u32 = 0,
    p_preserve_attachments: ?[*]const u32 = null,
};

pub const SubpassDependency = extern struct {
    src_subpass: u32 = 0,
    dst_subpass: u32 = 0,
    src_stage_mask: Flags = 0,
    dst_stage_mask: Flags = 0,
    src_access_mask: Flags = 0,
    dst_access_mask: Flags = 0,
    dependency_flags: Flags = 0,
};

pub const RenderPassCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    attachment_count: u32 = 0,
    p_attachments: ?[*]const AttachmentDescription = null,
    subpass_count: u32 = 0,
    p_subpasses: ?[*]const SubpassDescription = null,
    dependency_count: u32 = 0,
    p_dependencies: ?[*]const SubpassDependency = null,
};

pub const FramebufferCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    render_pass: RenderPass = .null_handle,
    attachment_count: u32 = 0,
    p_attachments: ?[*]const ImageView = null,
    width: u32 = 0,
    height: u32 = 0,
    layers: u32 = 1,
};

pub const ShaderModuleCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    code_size: usize = 0,
    p_code: [*]const u32,
};

pub const SpecializationMapEntry = extern struct {
    constant_id: u32 = 0,
    offset: u32 = 0,
    size: usize = 0,
};

pub const SpecializationInfo = extern struct {
    map_entry_count: u32 = 0,
    p_map_entries: ?[*]const SpecializationMapEntry = null,
    data_size: usize = 0,
    p_data: ?*const anyopaque = null,
};

pub const PipelineShaderStageCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    stage: Flags = 0,
    module: ShaderModule = .null_handle,
    p_name: [*:0]const u8 = "main",
    p_specialization_info: ?*const SpecializationInfo = null,
};

pub const VertexInputBindingDescription = extern struct {
    binding: u32 = 0,
    stride: u32 = 0,
    input_rate: i32 = VERTEX_INPUT_RATE_INSTANCE,
};

pub const VertexInputAttributeDescription = extern struct {
    location: u32 = 0,
    binding: u32 = 0,
    format: i32 = 0,
    offset: u32 = 0,
};

pub const PipelineVertexInputStateCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    vertex_binding_description_count: u32 = 0,
    p_vertex_binding_descriptions: ?[*]const VertexInputBindingDescription = null,
    vertex_attribute_description_count: u32 = 0,
    p_vertex_attribute_descriptions: ?[*]const VertexInputAttributeDescription = null,
};

pub const PipelineInputAssemblyStateCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    topology: i32 = PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP,
    primitive_restart_enable: Bool32 = FALSE,
};

pub const PipelineViewportStateCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    viewport_count: u32 = 1,
    p_viewports: ?[*]const Viewport = null,
    scissor_count: u32 = 1,
    p_scissors: ?[*]const Rect2D = null,
};

pub const PipelineRasterizationStateCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    depth_clamp_enable: Bool32 = FALSE,
    rasterizer_discard_enable: Bool32 = FALSE,
    polygon_mode: i32 = POLYGON_MODE_FILL,
    cull_mode: Flags = CULL_MODE_NONE,
    front_face: i32 = FRONT_FACE_COUNTER_CLOCKWISE,
    depth_bias_enable: Bool32 = FALSE,
    depth_bias_constant_factor: f32 = 0,
    depth_bias_clamp: f32 = 0,
    depth_bias_slope_factor: f32 = 0,
    line_width: f32 = 1.0,
};

pub const PipelineMultisampleStateCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    rasterization_samples: Flags = SAMPLE_COUNT_1_BIT,
    sample_shading_enable: Bool32 = FALSE,
    min_sample_shading: f32 = 1.0,
    p_sample_mask: ?*const u32 = null,
    alpha_to_coverage_enable: Bool32 = FALSE,
    alpha_to_one_enable: Bool32 = FALSE,
};

pub const PipelineColorBlendAttachmentState = extern struct {
    blend_enable: Bool32 = FALSE,
    src_color_blend_factor: i32 = BLEND_FACTOR_ONE,
    dst_color_blend_factor: i32 = BLEND_FACTOR_ZERO,
    color_blend_op: i32 = BLEND_OP_ADD,
    src_alpha_blend_factor: i32 = BLEND_FACTOR_ONE,
    dst_alpha_blend_factor: i32 = BLEND_FACTOR_ZERO,
    alpha_blend_op: i32 = BLEND_OP_ADD,
    color_write_mask: Flags = COLOR_COMPONENT_ALL,
};

pub const PipelineColorBlendStateCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    logic_op_enable: Bool32 = FALSE,
    logic_op: i32 = 0,
    attachment_count: u32 = 0,
    p_attachments: ?[*]const PipelineColorBlendAttachmentState = null,
    blend_constants: [4]f32 = .{ 0, 0, 0, 0 },
};

pub const PipelineDynamicStateCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    dynamic_state_count: u32 = 0,
    p_dynamic_states: ?[*]const i32 = null,
};

pub const PushConstantRange = extern struct {
    stage_flags: Flags = SHADER_STAGE_VERTEX_BIT,
    offset: u32 = 0,
    size: u32 = 0,
};

pub const PipelineLayoutCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    set_layout_count: u32 = 0,
    p_set_layouts: ?[*]const DescriptorSetLayout = null,
    push_constant_range_count: u32 = 0,
    p_push_constant_ranges: ?[*]const PushConstantRange = null,
};

pub const GraphicsPipelineCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    stage_count: u32 = 0,
    p_stages: ?[*]const PipelineShaderStageCreateInfo = null,
    p_vertex_input_state: ?*const PipelineVertexInputStateCreateInfo = null,
    p_input_assembly_state: ?*const PipelineInputAssemblyStateCreateInfo = null,
    p_tessellation_state: ?*const anyopaque = null,
    p_viewport_state: ?*const PipelineViewportStateCreateInfo = null,
    p_rasterization_state: ?*const PipelineRasterizationStateCreateInfo = null,
    p_multisample_state: ?*const PipelineMultisampleStateCreateInfo = null,
    p_depth_stencil_state: ?*const anyopaque = null,
    p_color_blend_state: ?*const PipelineColorBlendStateCreateInfo = null,
    p_dynamic_state: ?*const PipelineDynamicStateCreateInfo = null,
    layout: PipelineLayout = .null_handle,
    render_pass: RenderPass = .null_handle,
    subpass: u32 = 0,
    base_pipeline_handle: Pipeline = .null_handle,
    base_pipeline_index: i32 = -1,
};

pub const BufferCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_BUFFER_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    size: DeviceSize = 0,
    usage: Flags = 0,
    sharing_mode: i32 = SHARING_MODE_EXCLUSIVE,
    queue_family_index_count: u32 = 0,
    p_queue_family_indices: ?[*]const u32 = null,
};

pub const ImageCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_IMAGE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    image_type: i32 = IMAGE_TYPE_2D,
    format: i32 = FORMAT_R8G8B8A8_UNORM,
    extent: Extent3D = .{},
    mip_levels: u32 = 1,
    array_layers: u32 = 1,
    samples: Flags = SAMPLE_COUNT_1_BIT,
    tiling: i32 = IMAGE_TILING_OPTIMAL,
    usage: Flags = 0,
    sharing_mode: i32 = SHARING_MODE_EXCLUSIVE,
    queue_family_index_count: u32 = 0,
    p_queue_family_indices: ?[*]const u32 = null,
    initial_layout: i32 = IMAGE_LAYOUT_UNDEFINED,
};

pub const MemoryRequirements = extern struct {
    size: DeviceSize = 0,
    alignment: DeviceSize = 0,
    memory_type_bits: u32 = 0,
};

pub const MemoryAllocateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    p_next: ?*const anyopaque = null,
    allocation_size: DeviceSize = 0,
    memory_type_index: u32 = 0,
};

pub const SamplerCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    mag_filter: i32 = FILTER_NEAREST,
    min_filter: i32 = FILTER_NEAREST,
    mipmap_mode: i32 = SAMPLER_MIPMAP_MODE_NEAREST,
    address_mode_u: i32 = SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
    address_mode_v: i32 = SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
    address_mode_w: i32 = SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
    mip_lod_bias: f32 = 0,
    anisotropy_enable: Bool32 = FALSE,
    max_anisotropy: f32 = 1,
    compare_enable: Bool32 = FALSE,
    compare_op: i32 = 0,
    min_lod: f32 = 0,
    max_lod: f32 = 0,
    border_color: i32 = BORDER_COLOR_FLOAT_TRANSPARENT_BLACK,
    unnormalized_coordinates: Bool32 = FALSE,
};

pub const DescriptorSetLayoutBinding = extern struct {
    binding: u32 = 0,
    descriptor_type: i32 = DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    descriptor_count: u32 = 1,
    stage_flags: Flags = SHADER_STAGE_FRAGMENT_BIT,
    p_immutable_samplers: ?*const Sampler = null,
};

pub const DescriptorSetLayoutCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    binding_count: u32 = 0,
    p_bindings: ?[*]const DescriptorSetLayoutBinding = null,
};

pub const DescriptorPoolSize = extern struct {
    type: i32 = DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    descriptor_count: u32 = 1,
};

pub const DescriptorPoolCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
    max_sets: u32 = 1,
    pool_size_count: u32 = 0,
    p_pool_sizes: ?[*]const DescriptorPoolSize = null,
};

pub const DescriptorSetAllocateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
    p_next: ?*const anyopaque = null,
    descriptor_pool: DescriptorPool = .null_handle,
    descriptor_set_count: u32 = 0,
    p_set_layouts: ?[*]const DescriptorSetLayout = null,
};

pub const DescriptorImageInfo = extern struct {
    sampler: Sampler = .null_handle,
    image_view: ImageView = .null_handle,
    image_layout: i32 = IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
};

pub const WriteDescriptorSet = extern struct {
    s_type: i32 = STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
    p_next: ?*const anyopaque = null,
    dst_set: DescriptorSet = .null_handle,
    dst_binding: u32 = 0,
    dst_array_element: u32 = 0,
    descriptor_count: u32 = 1,
    descriptor_type: i32 = DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    p_image_info: ?[*]const DescriptorImageInfo = null,
    p_buffer_info: ?*const anyopaque = null,
    p_texel_buffer_view: ?*const anyopaque = null,
};

pub const CommandPoolCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
    queue_family_index: u32 = 0,
};

pub const CommandBufferAllocateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
    p_next: ?*const anyopaque = null,
    command_pool: CommandPool = .null_handle,
    level: i32 = COMMAND_BUFFER_LEVEL_PRIMARY,
    command_buffer_count: u32 = 1,
};

pub const CommandBufferBeginInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    p_inheritance_info: ?*const anyopaque = null,
};

pub const ClearValue = extern struct {
    color: [4]f32 = .{ 0, 0, 0, 1 },
};

pub const RenderPassBeginInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
    p_next: ?*const anyopaque = null,
    render_pass: RenderPass = .null_handle,
    framebuffer: Framebuffer = .null_handle,
    render_area: Rect2D = .{},
    clear_value_count: u32 = 0,
    p_clear_values: ?[*]const ClearValue = null,
};

pub const ImageSubresourceLayers = extern struct {
    aspect_mask: Flags = IMAGE_ASPECT_COLOR_BIT,
    mip_level: u32 = 0,
    base_array_layer: u32 = 0,
    layer_count: u32 = 1,
};

pub const BufferImageCopy = extern struct {
    buffer_offset: DeviceSize = 0,
    buffer_row_length: u32 = 0,
    buffer_image_height: u32 = 0,
    image_subresource: ImageSubresourceLayers = .{},
    image_offset: Offset3D = .{},
    image_extent: Extent3D = .{},
};

pub const ImageMemoryBarrier = extern struct {
    s_type: i32 = STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
    p_next: ?*const anyopaque = null,
    src_access_mask: Flags = 0,
    dst_access_mask: Flags = 0,
    old_layout: i32 = IMAGE_LAYOUT_UNDEFINED,
    new_layout: i32 = IMAGE_LAYOUT_UNDEFINED,
    src_queue_family_index: u32 = QUEUE_FAMILY_IGNORED,
    dst_queue_family_index: u32 = QUEUE_FAMILY_IGNORED,
    image: Image = .null_handle,
    subresource_range: ImageSubresourceRange = .{},
};

pub const FenceCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_FENCE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
};

pub const SemaphoreCreateInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO,
    p_next: ?*const anyopaque = null,
    flags: Flags = 0,
};

pub const SubmitInfo = extern struct {
    s_type: i32 = STRUCTURE_TYPE_SUBMIT_INFO,
    p_next: ?*const anyopaque = null,
    wait_semaphore_count: u32 = 0,
    p_wait_semaphores: ?[*]const Semaphore = null,
    p_wait_dst_stage_mask: ?[*]const Flags = null,
    command_buffer_count: u32 = 0,
    p_command_buffers: ?[*]const CommandBuffer = null,
    signal_semaphore_count: u32 = 0,
    p_signal_semaphores: ?[*]const Semaphore = null,
};

pub const PresentInfoKHR = extern struct {
    s_type: i32 = STRUCTURE_TYPE_PRESENT_INFO_KHR,
    p_next: ?*const anyopaque = null,
    wait_semaphore_count: u32 = 0,
    p_wait_semaphores: ?[*]const Semaphore = null,
    swapchain_count: u32 = 0,
    p_swapchains: ?[*]const SwapchainKHR = null,
    p_image_indices: ?[*]const u32 = null,
    p_results: ?[*]Result = null,
};

// Function pointer types
pub const PFN_vkVoidFunction = ?*const fn () callconv(VKAPI) void;
pub const PFN_vkGetInstanceProcAddr = *const fn (Instance, [*:0]const u8) callconv(VKAPI) PFN_vkVoidFunction;
pub const PFN_vkGetDeviceProcAddr = *const fn (Device, [*:0]const u8) callconv(VKAPI) PFN_vkVoidFunction;

pub const PFN_vkCreateInstance = *const fn (*const InstanceCreateInfo, ?*const anyopaque, *Instance) callconv(VKAPI) Result;
pub const PFN_vkEnumerateInstanceExtensionProperties = *const fn (?[*:0]const u8, *u32, ?[*]ExtensionProperties) callconv(VKAPI) Result;
pub const PFN_vkDestroyInstance = *const fn (Instance, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkCreateWin32SurfaceKHR = *const fn (Instance, *const Win32SurfaceCreateInfoKHR, ?*const anyopaque, *SurfaceKHR) callconv(VKAPI) Result;
pub const PFN_vkCreateWaylandSurfaceKHR = *const fn (Instance, *const WaylandSurfaceCreateInfoKHR, ?*const anyopaque, *SurfaceKHR) callconv(VKAPI) Result;
pub const PFN_vkDestroySurfaceKHR = *const fn (Instance, SurfaceKHR, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkEnumeratePhysicalDevices = *const fn (Instance, *u32, ?[*]PhysicalDevice) callconv(VKAPI) Result;
pub const PFN_vkGetPhysicalDeviceProperties = *const fn (PhysicalDevice, *PhysicalDevicePropertiesPrefix) callconv(VKAPI) void;
pub const PFN_vkGetPhysicalDeviceFeatures = *const fn (PhysicalDevice, *PhysicalDeviceFeatures) callconv(VKAPI) void;
pub const PFN_vkGetPhysicalDeviceQueueFamilyProperties = *const fn (PhysicalDevice, *u32, ?[*]QueueFamilyProperties) callconv(VKAPI) void;
pub const PFN_vkGetPhysicalDeviceMemoryProperties = *const fn (PhysicalDevice, *PhysicalDeviceMemoryProperties) callconv(VKAPI) void;
pub const PFN_vkEnumerateDeviceExtensionProperties = *const fn (PhysicalDevice, ?[*:0]const u8, *u32, ?[*]ExtensionProperties) callconv(VKAPI) Result;
pub const PFN_vkGetPhysicalDeviceSurfaceSupportKHR = *const fn (PhysicalDevice, u32, SurfaceKHR, *Bool32) callconv(VKAPI) Result;
pub const PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR = *const fn (PhysicalDevice, SurfaceKHR, *SurfaceCapabilitiesKHR) callconv(VKAPI) Result;
pub const PFN_vkGetPhysicalDeviceSurfaceFormatsKHR = *const fn (PhysicalDevice, SurfaceKHR, *u32, ?[*]SurfaceFormatKHR) callconv(VKAPI) Result;
pub const PFN_vkGetPhysicalDeviceSurfacePresentModesKHR = *const fn (PhysicalDevice, SurfaceKHR, *u32, ?[*]i32) callconv(VKAPI) Result;
pub const PFN_vkCreateDevice = *const fn (PhysicalDevice, *const DeviceCreateInfo, ?*const anyopaque, *Device) callconv(VKAPI) Result;

pub const PFN_vkDestroyDevice = *const fn (Device, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkGetDeviceQueue = *const fn (Device, u32, u32, *Queue) callconv(VKAPI) void;
pub const PFN_vkDeviceWaitIdle = *const fn (Device) callconv(VKAPI) Result;
pub const PFN_vkCreateSwapchainKHR = *const fn (Device, *const SwapchainCreateInfoKHR, ?*const anyopaque, *SwapchainKHR) callconv(VKAPI) Result;
pub const PFN_vkDestroySwapchainKHR = *const fn (Device, SwapchainKHR, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkGetSwapchainImagesKHR = *const fn (Device, SwapchainKHR, *u32, ?[*]Image) callconv(VKAPI) Result;
pub const PFN_vkAcquireNextImageKHR = *const fn (Device, SwapchainKHR, u64, Semaphore, Fence, *u32) callconv(VKAPI) Result;
pub const PFN_vkQueuePresentKHR = *const fn (Queue, *const PresentInfoKHR) callconv(VKAPI) Result;
pub const PFN_vkQueueSubmit = *const fn (Queue, u32, [*]const SubmitInfo, Fence) callconv(VKAPI) Result;

pub const PFN_vkCreateImage = *const fn (Device, *const ImageCreateInfo, ?*const anyopaque, *Image) callconv(VKAPI) Result;
pub const PFN_vkDestroyImage = *const fn (Device, Image, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkGetImageMemoryRequirements = *const fn (Device, Image, *MemoryRequirements) callconv(VKAPI) void;
pub const PFN_vkBindImageMemory = *const fn (Device, Image, DeviceMemory, DeviceSize) callconv(VKAPI) Result;
pub const PFN_vkCreateImageView = *const fn (Device, *const ImageViewCreateInfo, ?*const anyopaque, *ImageView) callconv(VKAPI) Result;
pub const PFN_vkDestroyImageView = *const fn (Device, ImageView, ?*const anyopaque) callconv(VKAPI) void;

pub const PFN_vkCreateBuffer = *const fn (Device, *const BufferCreateInfo, ?*const anyopaque, *Buffer) callconv(VKAPI) Result;
pub const PFN_vkDestroyBuffer = *const fn (Device, Buffer, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkGetBufferMemoryRequirements = *const fn (Device, Buffer, *MemoryRequirements) callconv(VKAPI) void;
pub const PFN_vkBindBufferMemory = *const fn (Device, Buffer, DeviceMemory, DeviceSize) callconv(VKAPI) Result;

pub const PFN_vkAllocateMemory = *const fn (Device, *const MemoryAllocateInfo, ?*const anyopaque, *DeviceMemory) callconv(VKAPI) Result;
pub const PFN_vkFreeMemory = *const fn (Device, DeviceMemory, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkMapMemory = *const fn (Device, DeviceMemory, DeviceSize, DeviceSize, Flags, *?*anyopaque) callconv(VKAPI) Result;
pub const PFN_vkUnmapMemory = *const fn (Device, DeviceMemory) callconv(VKAPI) void;

pub const PFN_vkCreateSampler = *const fn (Device, *const SamplerCreateInfo, ?*const anyopaque, *Sampler) callconv(VKAPI) Result;
pub const PFN_vkDestroySampler = *const fn (Device, Sampler, ?*const anyopaque) callconv(VKAPI) void;

pub const PFN_vkCreateDescriptorSetLayout = *const fn (Device, *const DescriptorSetLayoutCreateInfo, ?*const anyopaque, *DescriptorSetLayout) callconv(VKAPI) Result;
pub const PFN_vkDestroyDescriptorSetLayout = *const fn (Device, DescriptorSetLayout, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkCreateDescriptorPool = *const fn (Device, *const DescriptorPoolCreateInfo, ?*const anyopaque, *DescriptorPool) callconv(VKAPI) Result;
pub const PFN_vkDestroyDescriptorPool = *const fn (Device, DescriptorPool, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkAllocateDescriptorSets = *const fn (Device, *const DescriptorSetAllocateInfo, [*]DescriptorSet) callconv(VKAPI) Result;
pub const PFN_vkFreeDescriptorSets = *const fn (Device, DescriptorPool, u32, [*]const DescriptorSet) callconv(VKAPI) Result;
pub const PFN_vkUpdateDescriptorSets = *const fn (Device, u32, [*]const WriteDescriptorSet, u32, ?*const anyopaque) callconv(VKAPI) void;

pub const PFN_vkCreateShaderModule = *const fn (Device, *const ShaderModuleCreateInfo, ?*const anyopaque, *ShaderModule) callconv(VKAPI) Result;
pub const PFN_vkDestroyShaderModule = *const fn (Device, ShaderModule, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkCreatePipelineLayout = *const fn (Device, *const PipelineLayoutCreateInfo, ?*const anyopaque, *PipelineLayout) callconv(VKAPI) Result;
pub const PFN_vkDestroyPipelineLayout = *const fn (Device, PipelineLayout, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkCreateRenderPass = *const fn (Device, *const RenderPassCreateInfo, ?*const anyopaque, *RenderPass) callconv(VKAPI) Result;
pub const PFN_vkDestroyRenderPass = *const fn (Device, RenderPass, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkCreateGraphicsPipelines = *const fn (Device, u64, u32, [*]const GraphicsPipelineCreateInfo, ?*const anyopaque, [*]Pipeline) callconv(VKAPI) Result;
pub const PFN_vkDestroyPipeline = *const fn (Device, Pipeline, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkCreateFramebuffer = *const fn (Device, *const FramebufferCreateInfo, ?*const anyopaque, *Framebuffer) callconv(VKAPI) Result;
pub const PFN_vkDestroyFramebuffer = *const fn (Device, Framebuffer, ?*const anyopaque) callconv(VKAPI) void;

pub const PFN_vkCreateCommandPool = *const fn (Device, *const CommandPoolCreateInfo, ?*const anyopaque, *CommandPool) callconv(VKAPI) Result;
pub const PFN_vkDestroyCommandPool = *const fn (Device, CommandPool, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkAllocateCommandBuffers = *const fn (Device, *const CommandBufferAllocateInfo, [*]CommandBuffer) callconv(VKAPI) Result;
pub const PFN_vkResetCommandBuffer = *const fn (CommandBuffer, Flags) callconv(VKAPI) Result;
pub const PFN_vkBeginCommandBuffer = *const fn (CommandBuffer, *const CommandBufferBeginInfo) callconv(VKAPI) Result;
pub const PFN_vkEndCommandBuffer = *const fn (CommandBuffer) callconv(VKAPI) Result;

pub const PFN_vkCmdBeginRenderPass = *const fn (CommandBuffer, *const RenderPassBeginInfo, i32) callconv(VKAPI) void;
pub const PFN_vkCmdEndRenderPass = *const fn (CommandBuffer) callconv(VKAPI) void;
pub const PFN_vkCmdBindPipeline = *const fn (CommandBuffer, i32, Pipeline) callconv(VKAPI) void;
pub const PFN_vkCmdSetViewport = *const fn (CommandBuffer, u32, u32, [*]const Viewport) callconv(VKAPI) void;
pub const PFN_vkCmdSetScissor = *const fn (CommandBuffer, u32, u32, [*]const Rect2D) callconv(VKAPI) void;
pub const PFN_vkCmdBindDescriptorSets = *const fn (CommandBuffer, i32, PipelineLayout, u32, u32, [*]const DescriptorSet, u32, ?[*]const u32) callconv(VKAPI) void;
pub const PFN_vkCmdBindVertexBuffers = *const fn (CommandBuffer, u32, u32, [*]const Buffer, [*]const DeviceSize) callconv(VKAPI) void;
pub const PFN_vkCmdPushConstants = *const fn (CommandBuffer, PipelineLayout, Flags, u32, u32, *const anyopaque) callconv(VKAPI) void;
pub const PFN_vkCmdDraw = *const fn (CommandBuffer, u32, u32, u32, u32) callconv(VKAPI) void;
pub const PFN_vkCmdPipelineBarrier = *const fn (CommandBuffer, Flags, Flags, Flags, u32, ?*const anyopaque, u32, ?*const anyopaque, u32, ?[*]const ImageMemoryBarrier) callconv(VKAPI) void;
pub const PFN_vkCmdCopyBufferToImage = *const fn (CommandBuffer, Buffer, Image, i32, u32, [*]const BufferImageCopy) callconv(VKAPI) void;

pub const PFN_vkCreateFence = *const fn (Device, *const FenceCreateInfo, ?*const anyopaque, *Fence) callconv(VKAPI) Result;
pub const PFN_vkDestroyFence = *const fn (Device, Fence, ?*const anyopaque) callconv(VKAPI) void;
pub const PFN_vkWaitForFences = *const fn (Device, u32, [*]const Fence, Bool32, u64) callconv(VKAPI) Result;
pub const PFN_vkResetFences = *const fn (Device, u32, [*]const Fence) callconv(VKAPI) Result;

pub const PFN_vkCreateSemaphore = *const fn (Device, *const SemaphoreCreateInfo, ?*const anyopaque, *Semaphore) callconv(VKAPI) Result;
pub const PFN_vkDestroySemaphore = *const fn (Device, Semaphore, ?*const anyopaque) callconv(VKAPI) void;

pub const Loader = struct {
    dll: ?*anyopaque,
    getInstanceProcAddr: PFN_vkGetInstanceProcAddr,
    createInstance: PFN_vkCreateInstance,
    enumerateInstanceExtensionProperties: PFN_vkEnumerateInstanceExtensionProperties,

    // Instance functions
    destroyInstance: PFN_vkDestroyInstance = undefined,
    createWin32SurfaceKHR: ?PFN_vkCreateWin32SurfaceKHR = null,
    createWaylandSurfaceKHR: ?PFN_vkCreateWaylandSurfaceKHR = null,
    destroySurfaceKHR: PFN_vkDestroySurfaceKHR = undefined,
    enumeratePhysicalDevices: PFN_vkEnumeratePhysicalDevices = undefined,
    getPhysicalDeviceProperties: PFN_vkGetPhysicalDeviceProperties = undefined,
    getPhysicalDeviceFeatures: PFN_vkGetPhysicalDeviceFeatures = undefined,
    getPhysicalDeviceQueueFamilyProperties: PFN_vkGetPhysicalDeviceQueueFamilyProperties = undefined,
    getPhysicalDeviceMemoryProperties: PFN_vkGetPhysicalDeviceMemoryProperties = undefined,
    enumerateDeviceExtensionProperties: PFN_vkEnumerateDeviceExtensionProperties = undefined,
    getPhysicalDeviceSurfaceSupportKHR: PFN_vkGetPhysicalDeviceSurfaceSupportKHR = undefined,
    getPhysicalDeviceSurfaceCapabilitiesKHR: PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR = undefined,
    getPhysicalDeviceSurfaceFormatsKHR: PFN_vkGetPhysicalDeviceSurfaceFormatsKHR = undefined,
    getPhysicalDeviceSurfacePresentModesKHR: PFN_vkGetPhysicalDeviceSurfacePresentModesKHR = undefined,
    createDevice: PFN_vkCreateDevice = undefined,
    getDeviceProcAddr: PFN_vkGetDeviceProcAddr = undefined,

    // Device functions
    destroyDevice: PFN_vkDestroyDevice = undefined,
    getDeviceQueue: PFN_vkGetDeviceQueue = undefined,
    deviceWaitIdle: PFN_vkDeviceWaitIdle = undefined,
    createSwapchainKHR: PFN_vkCreateSwapchainKHR = undefined,
    destroySwapchainKHR: PFN_vkDestroySwapchainKHR = undefined,
    getSwapchainImagesKHR: PFN_vkGetSwapchainImagesKHR = undefined,
    acquireNextImageKHR: PFN_vkAcquireNextImageKHR = undefined,
    queuePresentKHR: PFN_vkQueuePresentKHR = undefined,
    queueSubmit: PFN_vkQueueSubmit = undefined,
    createImage: PFN_vkCreateImage = undefined,
    destroyImage: PFN_vkDestroyImage = undefined,
    getImageMemoryRequirements: PFN_vkGetImageMemoryRequirements = undefined,
    bindImageMemory: PFN_vkBindImageMemory = undefined,
    createImageView: PFN_vkCreateImageView = undefined,
    destroyImageView: PFN_vkDestroyImageView = undefined,
    createBuffer: PFN_vkCreateBuffer = undefined,
    destroyBuffer: PFN_vkDestroyBuffer = undefined,
    getBufferMemoryRequirements: PFN_vkGetBufferMemoryRequirements = undefined,
    bindBufferMemory: PFN_vkBindBufferMemory = undefined,
    allocateMemory: PFN_vkAllocateMemory = undefined,
    freeMemory: PFN_vkFreeMemory = undefined,
    mapMemory: PFN_vkMapMemory = undefined,
    unmapMemory: PFN_vkUnmapMemory = undefined,
    createSampler: PFN_vkCreateSampler = undefined,
    destroySampler: PFN_vkDestroySampler = undefined,
    createDescriptorSetLayout: PFN_vkCreateDescriptorSetLayout = undefined,
    destroyDescriptorSetLayout: PFN_vkDestroyDescriptorSetLayout = undefined,
    createDescriptorPool: PFN_vkCreateDescriptorPool = undefined,
    destroyDescriptorPool: PFN_vkDestroyDescriptorPool = undefined,
    allocateDescriptorSets: PFN_vkAllocateDescriptorSets = undefined,
    freeDescriptorSets: PFN_vkFreeDescriptorSets = undefined,
    updateDescriptorSets: PFN_vkUpdateDescriptorSets = undefined,
    createShaderModule: PFN_vkCreateShaderModule = undefined,
    destroyShaderModule: PFN_vkDestroyShaderModule = undefined,
    createPipelineLayout: PFN_vkCreatePipelineLayout = undefined,
    destroyPipelineLayout: PFN_vkDestroyPipelineLayout = undefined,
    createRenderPass: PFN_vkCreateRenderPass = undefined,
    destroyRenderPass: PFN_vkDestroyRenderPass = undefined,
    createGraphicsPipelines: PFN_vkCreateGraphicsPipelines = undefined,
    destroyPipeline: PFN_vkDestroyPipeline = undefined,
    createFramebuffer: PFN_vkCreateFramebuffer = undefined,
    destroyFramebuffer: PFN_vkDestroyFramebuffer = undefined,
    createCommandPool: PFN_vkCreateCommandPool = undefined,
    destroyCommandPool: PFN_vkDestroyCommandPool = undefined,
    allocateCommandBuffers: PFN_vkAllocateCommandBuffers = undefined,
    resetCommandBuffer: PFN_vkResetCommandBuffer = undefined,
    beginCommandBuffer: PFN_vkBeginCommandBuffer = undefined,
    endCommandBuffer: PFN_vkEndCommandBuffer = undefined,
    cmdBeginRenderPass: PFN_vkCmdBeginRenderPass = undefined,
    cmdEndRenderPass: PFN_vkCmdEndRenderPass = undefined,
    cmdBindPipeline: PFN_vkCmdBindPipeline = undefined,
    cmdSetViewport: PFN_vkCmdSetViewport = undefined,
    cmdSetScissor: PFN_vkCmdSetScissor = undefined,
    cmdBindDescriptorSets: PFN_vkCmdBindDescriptorSets = undefined,
    cmdBindVertexBuffers: PFN_vkCmdBindVertexBuffers = undefined,
    cmdPushConstants: PFN_vkCmdPushConstants = undefined,
    cmdDraw: PFN_vkCmdDraw = undefined,
    cmdPipelineBarrier: PFN_vkCmdPipelineBarrier = undefined,
    cmdCopyBufferToImage: PFN_vkCmdCopyBufferToImage = undefined,
    createFence: PFN_vkCreateFence = undefined,
    destroyFence: PFN_vkDestroyFence = undefined,
    waitForFences: PFN_vkWaitForFences = undefined,
    resetFences: PFN_vkResetFences = undefined,
    createSemaphore: PFN_vkCreateSemaphore = undefined,
    destroySemaphore: PFN_vkDestroySemaphore = undefined,

    pub fn load() !Loader {
        const dll: ?*anyopaque = if (builtin.os.tag == .windows)
            Win32Dyn.LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("vulkan-1.dll"))
        else if (builtin.os.tag == .linux)
            PosixDyn.dlopen("libvulkan.so.1", PosixDyn.RTLD_NOW) orelse PosixDyn.dlopen("libvulkan.so", PosixDyn.RTLD_NOW)
        else
            null;
        if (dll == null) return error.VulkanDllNotFound;
        errdefer {
            if (builtin.os.tag == .windows) {
                _ = Win32Dyn.FreeLibrary(dll);
            } else if (builtin.os.tag == .linux) {
                _ = PosixDyn.dlclose(dll);
            }
        }
        const proc = if (builtin.os.tag == .windows)
            Win32Dyn.GetProcAddress(dll, "vkGetInstanceProcAddr")
        else
            PosixDyn.dlsym(dll, "vkGetInstanceProcAddr");
        if (proc == null) return error.VulkanProcMissing;
        const gipa: PFN_vkGetInstanceProcAddr = @ptrCast(proc);
        const create_fn = gipa(null, "vkCreateInstance") orelse return error.VulkanProcMissing;
        const enum_fn = gipa(null, "vkEnumerateInstanceExtensionProperties") orelse return error.VulkanProcMissing;
        return .{
            .dll = dll,
            .getInstanceProcAddr = gipa,
            .createInstance = @ptrCast(create_fn),
            .enumerateInstanceExtensionProperties = @ptrCast(enum_fn),
        };
    }

    pub fn unload(l: *Loader) void {
        if (l.dll != null) {
            if (builtin.os.tag == .windows) {
                _ = Win32Dyn.FreeLibrary(l.dll);
            } else if (builtin.os.tag == .linux) {
                _ = PosixDyn.dlclose(l.dll);
            }
            l.dll = null;
        }
    }

    fn loadInstFn(l: *const Loader, inst: Instance, comptime T: type, name: [*:0]const u8) !T {
        const f = l.getInstanceProcAddr(inst, name) orelse return error.VulkanProcMissing;
        return @ptrCast(f);
    }

    fn loadDevFn(l: *const Loader, dev: Device, comptime T: type, name: [*:0]const u8) !T {
        const f = l.getDeviceProcAddr(dev, name) orelse return error.VulkanProcMissing;
        return @ptrCast(f);
    }

    pub fn loadInstance(l: *Loader, inst: Instance) !void {
        l.destroyInstance = try l.loadInstFn(inst, PFN_vkDestroyInstance, "vkDestroyInstance");
        if (builtin.os.tag == .windows) {
            l.createWin32SurfaceKHR = try l.loadInstFn(inst, PFN_vkCreateWin32SurfaceKHR, "vkCreateWin32SurfaceKHR");
        } else if (builtin.os.tag == .linux) {
            l.createWaylandSurfaceKHR = try l.loadInstFn(inst, PFN_vkCreateWaylandSurfaceKHR, "vkCreateWaylandSurfaceKHR");
        }
        l.destroySurfaceKHR = try l.loadInstFn(inst, PFN_vkDestroySurfaceKHR, "vkDestroySurfaceKHR");
        l.enumeratePhysicalDevices = try l.loadInstFn(inst, PFN_vkEnumeratePhysicalDevices, "vkEnumeratePhysicalDevices");
        l.getPhysicalDeviceProperties = try l.loadInstFn(inst, PFN_vkGetPhysicalDeviceProperties, "vkGetPhysicalDeviceProperties");
        l.getPhysicalDeviceFeatures = try l.loadInstFn(inst, PFN_vkGetPhysicalDeviceFeatures, "vkGetPhysicalDeviceFeatures");
        l.getPhysicalDeviceQueueFamilyProperties = try l.loadInstFn(inst, PFN_vkGetPhysicalDeviceQueueFamilyProperties, "vkGetPhysicalDeviceQueueFamilyProperties");
        l.getPhysicalDeviceMemoryProperties = try l.loadInstFn(inst, PFN_vkGetPhysicalDeviceMemoryProperties, "vkGetPhysicalDeviceMemoryProperties");
        l.enumerateDeviceExtensionProperties = try l.loadInstFn(inst, PFN_vkEnumerateDeviceExtensionProperties, "vkEnumerateDeviceExtensionProperties");
        l.getPhysicalDeviceSurfaceSupportKHR = try l.loadInstFn(inst, PFN_vkGetPhysicalDeviceSurfaceSupportKHR, "vkGetPhysicalDeviceSurfaceSupportKHR");
        l.getPhysicalDeviceSurfaceCapabilitiesKHR = try l.loadInstFn(inst, PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR, "vkGetPhysicalDeviceSurfaceCapabilitiesKHR");
        l.getPhysicalDeviceSurfaceFormatsKHR = try l.loadInstFn(inst, PFN_vkGetPhysicalDeviceSurfaceFormatsKHR, "vkGetPhysicalDeviceSurfaceFormatsKHR");
        l.getPhysicalDeviceSurfacePresentModesKHR = try l.loadInstFn(inst, PFN_vkGetPhysicalDeviceSurfacePresentModesKHR, "vkGetPhysicalDeviceSurfacePresentModesKHR");
        l.createDevice = try l.loadInstFn(inst, PFN_vkCreateDevice, "vkCreateDevice");
        l.getDeviceProcAddr = try l.loadInstFn(inst, PFN_vkGetDeviceProcAddr, "vkGetDeviceProcAddr");
    }

    pub fn loadDevice(l: *Loader, dev: Device) !void {
        l.destroyDevice = try l.loadDevFn(dev, PFN_vkDestroyDevice, "vkDestroyDevice");
        l.getDeviceQueue = try l.loadDevFn(dev, PFN_vkGetDeviceQueue, "vkGetDeviceQueue");
        l.deviceWaitIdle = try l.loadDevFn(dev, PFN_vkDeviceWaitIdle, "vkDeviceWaitIdle");
        l.createSwapchainKHR = try l.loadDevFn(dev, PFN_vkCreateSwapchainKHR, "vkCreateSwapchainKHR");
        l.destroySwapchainKHR = try l.loadDevFn(dev, PFN_vkDestroySwapchainKHR, "vkDestroySwapchainKHR");
        l.getSwapchainImagesKHR = try l.loadDevFn(dev, PFN_vkGetSwapchainImagesKHR, "vkGetSwapchainImagesKHR");
        l.acquireNextImageKHR = try l.loadDevFn(dev, PFN_vkAcquireNextImageKHR, "vkAcquireNextImageKHR");
        l.queuePresentKHR = try l.loadDevFn(dev, PFN_vkQueuePresentKHR, "vkQueuePresentKHR");
        l.queueSubmit = try l.loadDevFn(dev, PFN_vkQueueSubmit, "vkQueueSubmit");
        l.createImage = try l.loadDevFn(dev, PFN_vkCreateImage, "vkCreateImage");
        l.destroyImage = try l.loadDevFn(dev, PFN_vkDestroyImage, "vkDestroyImage");
        l.getImageMemoryRequirements = try l.loadDevFn(dev, PFN_vkGetImageMemoryRequirements, "vkGetImageMemoryRequirements");
        l.bindImageMemory = try l.loadDevFn(dev, PFN_vkBindImageMemory, "vkBindImageMemory");
        l.createImageView = try l.loadDevFn(dev, PFN_vkCreateImageView, "vkCreateImageView");
        l.destroyImageView = try l.loadDevFn(dev, PFN_vkDestroyImageView, "vkDestroyImageView");
        l.createBuffer = try l.loadDevFn(dev, PFN_vkCreateBuffer, "vkCreateBuffer");
        l.destroyBuffer = try l.loadDevFn(dev, PFN_vkDestroyBuffer, "vkDestroyBuffer");
        l.getBufferMemoryRequirements = try l.loadDevFn(dev, PFN_vkGetBufferMemoryRequirements, "vkGetBufferMemoryRequirements");
        l.bindBufferMemory = try l.loadDevFn(dev, PFN_vkBindBufferMemory, "vkBindBufferMemory");
        l.allocateMemory = try l.loadDevFn(dev, PFN_vkAllocateMemory, "vkAllocateMemory");
        l.freeMemory = try l.loadDevFn(dev, PFN_vkFreeMemory, "vkFreeMemory");
        l.mapMemory = try l.loadDevFn(dev, PFN_vkMapMemory, "vkMapMemory");
        l.unmapMemory = try l.loadDevFn(dev, PFN_vkUnmapMemory, "vkUnmapMemory");
        l.createSampler = try l.loadDevFn(dev, PFN_vkCreateSampler, "vkCreateSampler");
        l.destroySampler = try l.loadDevFn(dev, PFN_vkDestroySampler, "vkDestroySampler");
        l.createDescriptorSetLayout = try l.loadDevFn(dev, PFN_vkCreateDescriptorSetLayout, "vkCreateDescriptorSetLayout");
        l.destroyDescriptorSetLayout = try l.loadDevFn(dev, PFN_vkDestroyDescriptorSetLayout, "vkDestroyDescriptorSetLayout");
        l.createDescriptorPool = try l.loadDevFn(dev, PFN_vkCreateDescriptorPool, "vkCreateDescriptorPool");
        l.destroyDescriptorPool = try l.loadDevFn(dev, PFN_vkDestroyDescriptorPool, "vkDestroyDescriptorPool");
        l.allocateDescriptorSets = try l.loadDevFn(dev, PFN_vkAllocateDescriptorSets, "vkAllocateDescriptorSets");
        l.freeDescriptorSets = try l.loadDevFn(dev, PFN_vkFreeDescriptorSets, "vkFreeDescriptorSets");
        l.updateDescriptorSets = try l.loadDevFn(dev, PFN_vkUpdateDescriptorSets, "vkUpdateDescriptorSets");
        l.createShaderModule = try l.loadDevFn(dev, PFN_vkCreateShaderModule, "vkCreateShaderModule");
        l.destroyShaderModule = try l.loadDevFn(dev, PFN_vkDestroyShaderModule, "vkDestroyShaderModule");
        l.createPipelineLayout = try l.loadDevFn(dev, PFN_vkCreatePipelineLayout, "vkCreatePipelineLayout");
        l.destroyPipelineLayout = try l.loadDevFn(dev, PFN_vkDestroyPipelineLayout, "vkDestroyPipelineLayout");
        l.createRenderPass = try l.loadDevFn(dev, PFN_vkCreateRenderPass, "vkCreateRenderPass");
        l.destroyRenderPass = try l.loadDevFn(dev, PFN_vkDestroyRenderPass, "vkDestroyRenderPass");
        l.createGraphicsPipelines = try l.loadDevFn(dev, PFN_vkCreateGraphicsPipelines, "vkCreateGraphicsPipelines");
        l.destroyPipeline = try l.loadDevFn(dev, PFN_vkDestroyPipeline, "vkDestroyPipeline");
        l.createFramebuffer = try l.loadDevFn(dev, PFN_vkCreateFramebuffer, "vkCreateFramebuffer");
        l.destroyFramebuffer = try l.loadDevFn(dev, PFN_vkDestroyFramebuffer, "vkDestroyFramebuffer");
        l.createCommandPool = try l.loadDevFn(dev, PFN_vkCreateCommandPool, "vkCreateCommandPool");
        l.destroyCommandPool = try l.loadDevFn(dev, PFN_vkDestroyCommandPool, "vkDestroyCommandPool");
        l.allocateCommandBuffers = try l.loadDevFn(dev, PFN_vkAllocateCommandBuffers, "vkAllocateCommandBuffers");
        l.resetCommandBuffer = try l.loadDevFn(dev, PFN_vkResetCommandBuffer, "vkResetCommandBuffer");
        l.beginCommandBuffer = try l.loadDevFn(dev, PFN_vkBeginCommandBuffer, "vkBeginCommandBuffer");
        l.endCommandBuffer = try l.loadDevFn(dev, PFN_vkEndCommandBuffer, "vkEndCommandBuffer");
        l.cmdBeginRenderPass = try l.loadDevFn(dev, PFN_vkCmdBeginRenderPass, "vkCmdBeginRenderPass");
        l.cmdEndRenderPass = try l.loadDevFn(dev, PFN_vkCmdEndRenderPass, "vkCmdEndRenderPass");
        l.cmdBindPipeline = try l.loadDevFn(dev, PFN_vkCmdBindPipeline, "vkCmdBindPipeline");
        l.cmdSetViewport = try l.loadDevFn(dev, PFN_vkCmdSetViewport, "vkCmdSetViewport");
        l.cmdSetScissor = try l.loadDevFn(dev, PFN_vkCmdSetScissor, "vkCmdSetScissor");
        l.cmdBindDescriptorSets = try l.loadDevFn(dev, PFN_vkCmdBindDescriptorSets, "vkCmdBindDescriptorSets");
        l.cmdBindVertexBuffers = try l.loadDevFn(dev, PFN_vkCmdBindVertexBuffers, "vkCmdBindVertexBuffers");
        l.cmdPushConstants = try l.loadDevFn(dev, PFN_vkCmdPushConstants, "vkCmdPushConstants");
        l.cmdDraw = try l.loadDevFn(dev, PFN_vkCmdDraw, "vkCmdDraw");
        l.cmdPipelineBarrier = try l.loadDevFn(dev, PFN_vkCmdPipelineBarrier, "vkCmdPipelineBarrier");
        l.cmdCopyBufferToImage = try l.loadDevFn(dev, PFN_vkCmdCopyBufferToImage, "vkCmdCopyBufferToImage");
        l.createFence = try l.loadDevFn(dev, PFN_vkCreateFence, "vkCreateFence");
        l.destroyFence = try l.loadDevFn(dev, PFN_vkDestroyFence, "vkDestroyFence");
        l.waitForFences = try l.loadDevFn(dev, PFN_vkWaitForFences, "vkWaitForFences");
        l.resetFences = try l.loadDevFn(dev, PFN_vkResetFences, "vkResetFences");
        l.createSemaphore = try l.loadDevFn(dev, PFN_vkCreateSemaphore, "vkCreateSemaphore");
        l.destroySemaphore = try l.loadDevFn(dev, PFN_vkDestroySemaphore, "vkDestroySemaphore");
    }
};

comptime {
    std.debug.assert(@sizeOf(PhysicalDeviceFeatures) == 220);
    std.debug.assert(@offsetOf(PhysicalDeviceFeatures, "dual_src_blend") == 28);
    std.debug.assert(@sizeOf(VertexInputAttributeDescription) == 16);
    std.debug.assert(@sizeOf(VertexInputBindingDescription) == 12);
    std.debug.assert(@sizeOf(BufferImageCopy) == 56);
    std.debug.assert(@sizeOf(SwapchainCreateInfoKHR) == 104);
    std.debug.assert(@sizeOf(ImageMemoryBarrier) == 72);
    std.debug.assert(@sizeOf(WriteDescriptorSet) == 64);
    std.debug.assert(@sizeOf(PhysicalDeviceMemoryProperties) == 520);
}

test "Vulkan ABI struct layouts match specification" {
    try std.testing.expectEqual(@as(usize, 220), @sizeOf(PhysicalDeviceFeatures));
    try std.testing.expectEqual(@as(usize, 28), @offsetOf(PhysicalDeviceFeatures, "dual_src_blend"));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(VertexInputAttributeDescription));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(BufferImageCopy));
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(SwapchainCreateInfoKHR));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(ImageMemoryBarrier));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(WriteDescriptorSet));
    try std.testing.expectEqual(@as(usize, 144), @sizeOf(GraphicsPipelineCreateInfo));
    try std.testing.expectEqual(@as(usize, 520), @sizeOf(PhysicalDeviceMemoryProperties));
}

test "Vulkan loader loads platform library" {
    var loader = Loader.load() catch |err| switch (err) {
        error.VulkanDllNotFound => return,
        else => return err,
    };
    defer loader.unload();
    var count: u32 = 0;
    try std.testing.expectEqual(SUCCESS, loader.enumerateInstanceExtensionProperties(null, &count, null));
    try std.testing.expect(count > 0);
}
