//! Direct3D 11 back end: one instanced draw call per frame.
const std = @import("std");
const c = @import("c");
const com = @import("com.zig");
const render = @import("render");
const Quad = render.Quad;
const Rgb = @import("core").palette.Rgb;
const atlas_size = render.atlas_size;

pub const Gpu = struct {
    gpa: std.mem.Allocator,
    device: [*c]c.ID3D11Device = null,
    ctx: [*c]c.ID3D11DeviceContext = null,
    swap: [*c]c.IDXGISwapChain1 = null,
    /// Signalled when the swap chain can accept another frame.
    waitable: c.HANDLE = null,
    target: [*c]c.ID3D11RenderTargetView = null,
    atlas: [*c]c.ID3D11Texture2D = null,
    atlas_view: [*c]c.ID3D11ShaderResourceView = null,
    instances: [*c]c.ID3D11Buffer = null,
    instance_cap: usize = 0,
    globals: [*c]c.ID3D11Buffer = null,
    width: u32 = 0,
    height: u32 = 0,
    opacity: f32 = 1.0,

    const swap_flags = c.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;

    pub fn init(gpa: std.mem.Allocator, hwnd: c.HWND, width: u32, height: u32) !Gpu {
        var r: Gpu = .{ .gpa = gpa, .width = @max(width, 1), .height = @max(height, 1) };
        const drivers = [_]c.D3D_DRIVER_TYPE{ c.D3D_DRIVER_TYPE_HARDWARE, c.D3D_DRIVER_TYPE_WARP };
        const flags = c.D3D11_CREATE_DEVICE_SINGLETHREADED | c.D3D11_CREATE_DEVICE_BGRA_SUPPORT;
        for (drivers) |d| {
            if (c.D3D11CreateDevice(null, d, null, flags, null, 0, c.D3D11_SDK_VERSION, &r.device, null, &r.ctx) >= 0) break;
        }
        if (r.device == null) return error.NoDevice;
        try r.createSwapChain(hwnd);
        try r.createTarget();
        try r.createPipeline();
        return r;
    }

    fn createSwapChain(r: *Gpu, hwnd: c.HWND) !void {
        var raw: ?*anyopaque = null;
        try com.check(r.device.*.lpVtbl.*.QueryInterface.?(r.device, &com.IID_IDXGIDevice, &raw));
        const dxgi: [*c]c.IDXGIDevice = @ptrCast(@alignCast(raw));
        defer com.release(dxgi);
        var adapter: [*c]c.IDXGIAdapter = null;
        try com.check(dxgi.*.lpVtbl.*.GetAdapter.?(dxgi, &adapter));
        defer com.release(adapter);
        try com.check(adapter.*.lpVtbl.*.GetParent.?(adapter, &com.IID_IDXGIFactory2, &raw));
        const factory: [*c]c.IDXGIFactory2 = @ptrCast(@alignCast(raw));
        defer com.release(factory);

        var d = std.mem.zeroes(c.DXGI_SWAP_CHAIN_DESC1);
        d.Width = r.width;
        d.Height = r.height;
        d.Format = c.DXGI_FORMAT_B8G8R8A8_UNORM;
        d.SampleDesc.Count = 1;
        d.BufferUsage = c.DXGI_USAGE_RENDER_TARGET_OUTPUT;
        d.BufferCount = 2;
        d.Scaling = c.DXGI_SCALING_NONE;
        d.SwapEffect = c.DXGI_SWAP_EFFECT_FLIP_DISCARD;
        d.Flags = swap_flags;
        try com.check(factory.*.lpVtbl.*.CreateSwapChainForHwnd.?(factory, @ptrCast(r.device), hwnd, &d, null, null, &r.swap));
        _ = factory.*.lpVtbl.*.MakeWindowAssociation.?(factory, hwnd, c.DXGI_MWA_NO_ALT_ENTER);

        try com.check(r.swap.*.lpVtbl.*.QueryInterface.?(r.swap, &com.IID_IDXGISwapChain2, &raw));
        const s2: [*c]c.IDXGISwapChain2 = @ptrCast(@alignCast(raw));
        defer com.release(s2);
        _ = s2.*.lpVtbl.*.SetMaximumFrameLatency.?(s2, 1);
        r.waitable = s2.*.lpVtbl.*.GetFrameLatencyWaitableObject.?(s2);
    }

    fn createTarget(r: *Gpu) !void {
        var raw: ?*anyopaque = null;
        try com.check(r.swap.*.lpVtbl.*.GetBuffer.?(r.swap, 0, &com.IID_ID3D11Texture2D, &raw));
        const tex: [*c]c.ID3D11Texture2D = @ptrCast(@alignCast(raw));
        defer com.release(tex);
        try com.check(r.device.*.lpVtbl.*.CreateRenderTargetView.?(r.device, @ptrCast(tex), null, &r.target));
    }

    fn createPipeline(r: *Gpu) !void {
        const dv = r.device.*.lpVtbl;
        const cv = r.ctx.*.lpVtbl;

        const vs_code = @embedFile("vs.cso");
        const ps_code = @embedFile("ps.cso");

        var vs: [*c]c.ID3D11VertexShader = null;
        try com.check(dv.*.CreateVertexShader.?(r.device, vs_code.ptr, vs_code.len, null, &vs));
        var ps: [*c]c.ID3D11PixelShader = null;
        try com.check(dv.*.CreatePixelShader.?(r.device, ps_code.ptr, ps_code.len, null, &ps));

        const e = struct {
            fn f(name: [*:0]const u8, format: c.DXGI_FORMAT, offset: c.UINT) c.D3D11_INPUT_ELEMENT_DESC {
                return .{
                    .SemanticName = name,
                    .SemanticIndex = 0,
                    .Format = format,
                    .InputSlot = 0,
                    .AlignedByteOffset = offset,
                    .InputSlotClass = c.D3D11_INPUT_PER_INSTANCE_DATA,
                    .InstanceDataStepRate = 1,
                };
            }
        }.f;
        const layout_desc = [_]c.D3D11_INPUT_ELEMENT_DESC{
            e("POS", c.DXGI_FORMAT_R16G16_SINT, 0),
            e("SIZE", c.DXGI_FORMAT_R16G16_UINT, 4),
            e("UV", c.DXGI_FORMAT_R16G16_UINT, 8),
            e("KIND", c.DXGI_FORMAT_R16G16_UINT, 12),
            e("COLOR", c.DXGI_FORMAT_R8G8B8A8_UNORM, 16),
        };
        var layout: [*c]c.ID3D11InputLayout = null;
        try com.check(dv.*.CreateInputLayout.?(r.device, &layout_desc, layout_desc.len, vs_code.ptr, vs_code.len, &layout));

        // Dual-source blending gives each subpixel its own coverage.
        var bd = std.mem.zeroes(c.D3D11_BLEND_DESC);
        bd.RenderTarget[0] = .{
            .BlendEnable = 1,
            .SrcBlend = c.D3D11_BLEND_SRC1_COLOR,
            .DestBlend = c.D3D11_BLEND_INV_SRC1_COLOR,
            .BlendOp = c.D3D11_BLEND_OP_ADD,
            .SrcBlendAlpha = c.D3D11_BLEND_ONE,
            .DestBlendAlpha = c.D3D11_BLEND_ZERO,
            .BlendOpAlpha = c.D3D11_BLEND_OP_ADD,
            .RenderTargetWriteMask = c.D3D11_COLOR_WRITE_ENABLE_ALL,
        };
        var blend: [*c]c.ID3D11BlendState = null;
        try com.check(dv.*.CreateBlendState.?(r.device, &bd, &blend));

        var td = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
        td.Width = atlas_size;
        td.Height = atlas_size;
        td.MipLevels = 1;
        td.ArraySize = 1;
        td.Format = c.DXGI_FORMAT_R8G8B8A8_UNORM;
        td.SampleDesc.Count = 1;
        td.BindFlags = c.D3D11_BIND_SHADER_RESOURCE;
        try com.check(dv.*.CreateTexture2D.?(r.device, &td, null, &r.atlas));
        try com.check(dv.*.CreateShaderResourceView.?(r.device, @ptrCast(r.atlas), null, &r.atlas_view));

        r.globals = try r.dynamicBuffer(16, c.D3D11_BIND_CONSTANT_BUFFER);

        // Nothing else uses this context, so the pipeline is bound once. References are kept by it.
        cv.*.VSSetShader.?(r.ctx, vs, null, 0);
        cv.*.PSSetShader.?(r.ctx, ps, null, 0);
        cv.*.IASetInputLayout.?(r.ctx, layout);
        cv.*.IASetPrimitiveTopology.?(r.ctx, c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        cv.*.OMSetBlendState.?(r.ctx, blend, null, 0xffffffff);
        cv.*.VSSetConstantBuffers.?(r.ctx, 0, 1, &r.globals);
        cv.*.PSSetShaderResources.?(r.ctx, 0, 1, &r.atlas_view);
        com.release(vs);
        com.release(ps);
        com.release(layout);
        com.release(blend);
    }

    fn dynamicBuffer(r: *Gpu, size: usize, bind: c_int) ![*c]c.ID3D11Buffer {
        var d = std.mem.zeroes(c.D3D11_BUFFER_DESC);
        d.ByteWidth = @intCast(size);
        d.Usage = c.D3D11_USAGE_DYNAMIC;
        d.BindFlags = @intCast(bind);
        d.CPUAccessFlags = c.D3D11_CPU_ACCESS_WRITE;
        var b: [*c]c.ID3D11Buffer = null;
        try com.check(r.device.*.lpVtbl.*.CreateBuffer.?(r.device, &d, null, &b));
        return b;
    }

    fn map(r: *Gpu, b: [*c]c.ID3D11Buffer) ![*]u8 {
        var m: c.D3D11_MAPPED_SUBRESOURCE = undefined;
        try com.check(r.ctx.*.lpVtbl.*.Map.?(r.ctx, @ptrCast(b), 0, c.D3D11_MAP_WRITE_DISCARD, 0, &m));
        return @ptrCast(m.pData.?);
    }
    fn unmap(r: *Gpu, b: [*c]c.ID3D11Buffer) void {
        r.ctx.*.lpVtbl.*.Unmap.?(r.ctx, @ptrCast(b), 0);
    }

    pub fn resize(r: *Gpu, width: u32, height: u32) !void {
        const w = @max(width, 1);
        const h = @max(height, 1);
        if (w == r.width and h == r.height) return;
        r.ctx.*.lpVtbl.*.OMSetRenderTargets.?(r.ctx, 0, null, null);
        com.release(r.target);
        r.target = null;
        try com.check(r.swap.*.lpVtbl.*.ResizeBuffers.?(r.swap, 0, w, h, c.DXGI_FORMAT_UNKNOWN, swap_flags));
        r.width = w;
        r.height = h;
        try r.createTarget();
    }

    /// Copies an RGBA glyph into the atlas.
    pub fn upload(r: *Gpu, x: u32, y: u32, w: u32, h: u32, rgba: []const u8) void {
        const box: c.D3D11_BOX = .{ .left = x, .top = y, .front = 0, .right = x + w, .bottom = y + h, .back = 1 };
        r.ctx.*.lpVtbl.*.UpdateSubresource.?(r.ctx, @ptrCast(r.atlas), 0, &box, rgba.ptr, w * 4, 0);
    }

    /// Draws `back` and then `front` over a cleared window.
    pub fn present(r: *Gpu, bg: Rgb, back: []const Quad, front: []const Quad) !void {
        const cv = r.ctx.*.lpVtbl;
        const n = back.len + front.len;
        if (n > r.instance_cap) {
            com.release(r.instances);
            r.instances = null;
            r.instance_cap = 0;
            const cap = try std.math.ceilPowerOfTwo(usize, @max(n, 4096));
            r.instances = try r.dynamicBuffer(cap * @sizeOf(Quad), c.D3D11_BIND_VERTEX_BUFFER);
            r.instance_cap = cap;
        }
        if (n > 0) {
            const dst = try r.map(r.instances);
            const a = std.mem.sliceAsBytes(back);
            const b = std.mem.sliceAsBytes(front);
            @memcpy(dst[0..a.len], a);
            @memcpy(dst[a.len..][0..b.len], b);
            r.unmap(r.instances);
        }
        {
            const dst = try r.map(r.globals);
            const v = [4]f32{ 1 / @as(f32, @floatFromInt(r.width)), 1 / @as(f32, @floatFromInt(r.height)), 0, 0 };
            @memcpy(dst[0..16], std.mem.asBytes(&v));
            r.unmap(r.globals);
        }
        const clear = [4]f32{ @as(f32, @floatFromInt(bg.r)) / 255, @as(f32, @floatFromInt(bg.g)) / 255, @as(f32, @floatFromInt(bg.b)) / 255, r.opacity };
        // Flip-model presentation unbinds the target every frame.
        cv.*.OMSetRenderTargets.?(r.ctx, 1, &r.target, null);
        cv.*.ClearRenderTargetView.?(r.ctx, r.target, &clear);
        var vp = std.mem.zeroes(c.D3D11_VIEWPORT);
        vp.Width = @floatFromInt(r.width);
        vp.Height = @floatFromInt(r.height);
        vp.MaxDepth = 1;
        cv.*.RSSetViewports.?(r.ctx, 1, &vp);
        if (n > 0) {
            const stride: c.UINT = @sizeOf(Quad);
            const offset: c.UINT = 0;
            cv.*.IASetVertexBuffers.?(r.ctx, 0, 1, &r.instances, &stride, &offset);
            cv.*.DrawInstanced.?(r.ctx, 4, @intCast(n), 0, 0);
        }
        try com.check(r.swap.*.lpVtbl.*.Present.?(r.swap, 1, 0));
    }
};
