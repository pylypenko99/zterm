//! Wayland SHM software renderer backend with triple buffering, RGBA glyph atlas
//! (LCD subpixel + BGRA color emoji), premultiplied opacity, Kitty/Sixel image blitting,
//! and stripe-level dirty damage tracking.
const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const core = @import("core");
const render = @import("render");
const Rgb = core.palette.Rgb;
const Quad = render.Quad;
const atlas_size = render.atlas_size;

pub const DamageRect = struct { x: i32, y: i32, w: i32, h: i32 };

pub const DrawImage = render.DrawImage;

const stripe_h: u32 = 16;

const Slot = struct {
    pool: ?*c.wl_shm_pool = null,
    buf: ?*c.wl_buffer = null,
    mem: []align(std.heap.page_size_min) u8 = &.{},
    fd: linux.fd_t = -1,
    width: u32 = 0,
    height: u32 = 0,
    alpha: bool = false,
    busy: bool = false,
    stripe_hash: []u64 = &.{},
    valid: bool = false,

    fn destroy(s: *Slot, gpa: std.mem.Allocator) void {
        if (s.buf) |b| c.wl_buffer_destroy(b);
        if (s.pool) |p| c.wl_shm_pool_destroy(p);
        if (s.mem.len > 0) _ = linux.munmap(s.mem.ptr, s.mem.len);
        if (s.fd >= 0) _ = linux.close(s.fd);
        if (s.stripe_hash.len > 0) gpa.free(s.stripe_hash);
        s.* = .{};
    }
};

fn onBufferRelease(data: ?*anyopaque, _: ?*c.wl_buffer) callconv(.c) void {
    const slot: *Slot = @ptrCast(@alignCast(data.?));
    slot.busy = false;
}

const buffer_listener = c.wl_buffer_listener{ .release = onBufferRelease };

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub const identity_lut: [256]u8 = blk: {
    var t: [256]u8 = undefined;
    for (0..256) |i| t[i] = @intCast(i);
    break :blk t;
};

pub fn computeContrastLut(contrast: f32) [256]u8 {
    const c_clamped = std.math.clamp(contrast, 0.1, 4.0);
    if (@abs(c_clamped - 1.0) <= 0.001) return identity_lut;
    const inv = 1.0 / @as(f64, c_clamped);
    var lut: [256]u8 = undefined;
    lut[0] = 0;
    lut[255] = 255;
    for (1..255) |i| {
        const x = @as(f64, @floatFromInt(i)) / 255.0;
        const y = std.math.clamp(std.math.pow(f64, x, inv), 0.0, 1.0);
        lut[i] = @intFromFloat(@round(y * 255.0));
    }
    return lut;
}

pub const ShmGpu = struct {
    gpa: std.mem.Allocator,
    shm: *c.wl_shm,
    width: u32,
    height: u32,
    opacity: f32 = 1.0,
    opacity_cells: bool = false,
    gamma_blending: bool = false,
    text_contrast: f32 = 1.0,
    contrast_identity: bool = true,
    contrast_lut: [256]u8 = identity_lut,
    atlas: []align(std.heap.page_size_min) u8,
    slots: [3]Slot = @splat(.{}),
    last_slot: usize = 0,
    pending_damage: std.ArrayList(DamageRect) = .empty,
    stripe_lists_back: std.ArrayList(std.ArrayList(u32)) = .empty,
    stripe_lists_front: std.ArrayList(std.ArrayList(u32)) = .empty,
    stripe_lists_overlay: std.ArrayList(std.ArrayList(u32)) = .empty,
    stripe_lists_img: std.ArrayList(std.ArrayList(u32)) = .empty,
    stripe_hashes: std.ArrayList(u64) = .empty,
    log_timer: bool = false,

    pub fn init(gpa: std.mem.Allocator, shm: *c.wl_shm, width: u32, height: u32, log_timer: bool) !ShmGpu {
        const atlas_bytes: usize = atlas_size * atlas_size * 4;
        // Demand-paged anonymous mmap avoids zero-filling 16 MiB upfront and cuts per-window RSS.
        const map_rc = linux.mmap(null, atlas_bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(map_rc) != .SUCCESS) return error.OutOfMemory;
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(map_rc);
        return .{
            .gpa = gpa,
            .shm = shm,
            .width = @max(width, 1),
            .height = @max(height, 1),
            .atlas = ptr[0..atlas_bytes],
            .log_timer = log_timer,
        };
    }

    pub fn deinit(g: *ShmGpu) void {
        for (&g.slots) |*s| s.destroy(g.gpa);
        for (g.stripe_lists_back.items) |*l| l.deinit(g.gpa);
        g.stripe_lists_back.deinit(g.gpa);
        for (g.stripe_lists_front.items) |*l| l.deinit(g.gpa);
        g.stripe_lists_front.deinit(g.gpa);
        for (g.stripe_lists_overlay.items) |*l| l.deinit(g.gpa);
        g.stripe_lists_overlay.deinit(g.gpa);
        for (g.stripe_lists_img.items) |*l| l.deinit(g.gpa);
        g.stripe_lists_img.deinit(g.gpa);
        g.stripe_hashes.deinit(g.gpa);
        g.pending_damage.deinit(g.gpa);
        _ = linux.munmap(g.atlas.ptr, g.atlas.len);
    }

    pub fn setOpacity(g: *ShmGpu, opacity: f32, opacity_cells: bool) void {
        const clamped = std.math.clamp(opacity, 0.0, 1.0);
        if (@abs(clamped - g.opacity) > 0.001 or opacity_cells != g.opacity_cells) {
            g.opacity = clamped;
            g.opacity_cells = opacity_cells;
            for (&g.slots) |*s| s.valid = false;
        }
    }

    pub fn setGammaBlending(g: *ShmGpu, enabled: bool) void {
        if (enabled != g.gamma_blending) {
            g.gamma_blending = enabled;
            for (&g.slots) |*s| s.valid = false;
        }
    }

    pub fn setTextContrast(g: *ShmGpu, contrast: f32) void {
        const clamped = std.math.clamp(contrast, 0.1, 4.0);
        if (@abs(clamped - g.text_contrast) > 0.001) {
            g.text_contrast = clamped;
            g.contrast_identity = @abs(clamped - 1.0) <= 0.001;
            g.contrast_lut = computeContrastLut(clamped);
            for (&g.slots) |*s| s.valid = false;
        }
    }

    pub fn resize(g: *ShmGpu, w: u32, h: u32) !void {
        const nw = @max(w, 1);
        const nh = @max(h, 1);
        if (nw == g.width and nh == g.height) return;
        g.width = nw;
        g.height = nh;
        for (&g.slots) |*s| {
            if (!s.busy) s.destroy(g.gpa) else s.valid = false;
        }
    }

    pub fn upload(g: *ShmGpu, x: u32, y: u32, w: u32, h: u32, rgba: []const u8) void {
        for (0..h) |row| {
            const dst_off = ((y + row) * atlas_size + x) * 4;
            const src_off = row * w * 4;
            @memcpy(g.atlas[dst_off..][0 .. w * 4], rgba[src_off..][0 .. w * 4]);
        }
    }

    fn allocSlot(g: *ShmGpu, s: *Slot, stripes: usize, use_alpha: bool) !void {
        s.destroy(g.gpa);
        const stride = g.width * 4;
        const size: usize = @as(usize, stride) * g.height;
        const fd_rc = linux.memfd_create("zterm-shm", linux.MFD.CLOEXEC);
        if (linux.errno(fd_rc) != .SUCCESS) return error.Memfd;
        const fd: linux.fd_t = @intCast(fd_rc);
        errdefer _ = linux.close(fd);
        if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.Truncate;
        const map_rc = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(map_rc) != .SUCCESS) return error.Mmap;
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(map_rc);
        errdefer _ = linux.munmap(ptr, size);

        const pool = c.wl_shm_create_pool(g.shm, fd, @intCast(size)) orelse return error.ShmPool;
        errdefer c.wl_shm_pool_destroy(pool);
        const fmt: u32 = if (use_alpha) c.WL_SHM_FORMAT_ARGB8888 else c.WL_SHM_FORMAT_XRGB8888;
        const buf = c.wl_shm_pool_create_buffer(pool, 0, @intCast(g.width), @intCast(g.height), @intCast(stride), fmt) orelse return error.ShmBuffer;
        _ = c.wl_buffer_add_listener(buf, &buffer_listener, s);

        const hashes = try g.gpa.alloc(u64, stripes);
        @memset(hashes, 0);

        s.* = .{
            .pool = pool,
            .buf = buf,
            .mem = ptr[0..size],
            .fd = fd,
            .width = g.width,
            .height = g.height,
            .alpha = use_alpha,
            .busy = false,
            .stripe_hash = hashes,
            .valid = false,
        };
    }

    pub fn acquireBuffer(g: *ShmGpu) !*Slot {
        const use_alpha = g.opacity < 0.999;
        const stripes = (g.height + stripe_h - 1) / stripe_h;
        for (&g.slots, 0..) |*s, idx| {
            if (s.busy) continue;
            if (s.buf == null or s.width != g.width or s.height != g.height or s.alpha != use_alpha) {
                try g.allocSlot(s, stripes, use_alpha);
            }
            g.last_slot = idx;
            return s;
        }
        return error.NoFreeBuffer;
    }

    pub fn currentBuffer(g: *ShmGpu) ?*c.wl_buffer {
        return g.slots[g.last_slot].buf;
    }

    pub fn markCommitted(g: *ShmGpu) void {
        g.slots[g.last_slot].busy = true;
    }

    fn ensureStripes(g: *ShmGpu, n: usize) !void {
        while (g.stripe_lists_back.items.len < n) {
            try g.stripe_lists_back.append(g.gpa, .empty);
            try g.stripe_lists_front.append(g.gpa, .empty);
            try g.stripe_lists_overlay.append(g.gpa, .empty);
            try g.stripe_lists_img.append(g.gpa, .empty);
        }
        for (g.stripe_lists_back.items[0..n]) |*l| l.clearRetainingCapacity();
        for (g.stripe_lists_front.items[0..n]) |*l| l.clearRetainingCapacity();
        for (g.stripe_lists_overlay.items[0..n]) |*l| l.clearRetainingCapacity();
        for (g.stripe_lists_img.items[0..n]) |*l| l.clearRetainingCapacity();
        try g.stripe_hashes.resize(g.gpa, n);
    }

    inline fn mix64(h: u64, v: u64) u64 {
        return (h ^ v) *% 0x9e3779b97f4a7c15;
    }

    inline fn hashQuad(h: *u64, q: Quad) void {
        const words: *align(1) const [2]u64 = @ptrCast(&q);
        const tail: *align(1) const u32 = @ptrCast(@as([*]const u8, @ptrCast(&q)) + 16);
        h.* = mix64(mix64(mix64(h.*, words[0]), words[1]), tail.*);
    }

    inline fn hashImage(h: *u64, im: DrawImage) void {
        h.* = mix64(mix64(mix64(h.*, im.id), im.gen), @as(u64, @bitCast([2]i32{ im.dst_x, im.dst_y })));
        h.* = mix64(h.*, @as(u64, @bitCast([2]i32{ im.dst_w, im.dst_h })));
        h.* = mix64(h.*, @as(u64, @bitCast([2]u32{ im.src_x, im.src_y })));
        h.* = mix64(h.*, @as(u64, @bitCast([2]u32{ im.src_w, im.src_h })));
        h.* = mix64(h.*, @as(u32, @bitCast(im.z_index)));
    }

    pub fn present(g: *ShmGpu, bg: Rgb, back: []const Quad, front: []const Quad) !void {
        return g.presentWithImages(bg, back, front, &.{}, &.{});
    }

    pub fn presentWithImages(g: *ShmGpu, bg: Rgb, back: []const Quad, front: []const Quad, overlay: []const Quad, images: []const DrawImage) !void {
        const t0 = if (g.log_timer) nowNs() else 0;
        const slot = try g.acquireBuffer();
        const stripes: usize = (g.height + stripe_h - 1) / stripe_h;
        try g.ensureStripes(stripes);
        g.pending_damage.clearRetainingCapacity();

        const has_imgs = images.len > 0;
        for (back, 0..) |q, qi| {
            if (q.w == 0 or q.h == 0) continue;
            const y0 = @max(0, @as(i32, q.y));
            const y1 = @min(@as(i32, @intCast(g.height)), @as(i32, q.y) + @as(i32, q.h));
            if (y0 >= y1) continue;
            const s0: usize = @intCast(@divTrunc(y0, @as(i32, @intCast(stripe_h))));
            const s1: usize = @intCast(@divTrunc(y1 - 1, @as(i32, @intCast(stripe_h))));
            for (s0..s1 + 1) |si| try g.stripe_lists_back.items[si].append(g.gpa, @intCast(qi));
        }
        for (front, 0..) |q, qi| {
            if (q.w == 0 or q.h == 0) continue;
            const y0 = @max(0, @as(i32, q.y));
            const y1 = @min(@as(i32, @intCast(g.height)), @as(i32, q.y) + @as(i32, q.h));
            if (y0 >= y1) continue;
            const s0: usize = @intCast(@divTrunc(y0, @as(i32, @intCast(stripe_h))));
            const s1: usize = @intCast(@divTrunc(y1 - 1, @as(i32, @intCast(stripe_h))));
            for (s0..s1 + 1) |si| try g.stripe_lists_front.items[si].append(g.gpa, @intCast(qi));
        }
        for (overlay, 0..) |q, qi| {
            if (q.w == 0 or q.h == 0) continue;
            const y0 = @max(0, @as(i32, q.y));
            const y1 = @min(@as(i32, @intCast(g.height)), @as(i32, q.y) + @as(i32, q.h));
            if (y0 >= y1) continue;
            const s0: usize = @intCast(@divTrunc(y0, @as(i32, @intCast(stripe_h))));
            const s1: usize = @intCast(@divTrunc(y1 - 1, @as(i32, @intCast(stripe_h))));
            for (s0..s1 + 1) |si| try g.stripe_lists_overlay.items[si].append(g.gpa, @intCast(qi));
        }
        if (has_imgs) {
            for (images, 0..) |im, ii| {
                if (im.dst_w <= 0 or im.dst_h <= 0) continue;
                const y0 = @max(0, im.dst_y);
                const y1 = @min(@as(i32, @intCast(g.height)), im.dst_y + im.dst_h);
                if (y0 >= y1) continue;
                const s0: usize = @intCast(@divTrunc(y0, @as(i32, @intCast(stripe_h))));
                const s1: usize = @intCast(@divTrunc(y1 - 1, @as(i32, @intCast(stripe_h))));
                for (s0..s1 + 1) |si| try g.stripe_lists_img.items[si].append(g.gpa, @intCast(ii));
            }
        }

        const pixels: [*]u32 = @ptrCast(@alignCast(slot.mem.ptr));
        const bg_a: u32 = if (slot.alpha) @intFromFloat(@round(g.opacity * 255.0)) else 255;
        const bg_r: u32 = (bg.r * bg_a + 127) / 255;
        const bg_g: u32 = (bg.g * bg_a + 127) / 255;
        const bg_b: u32 = (bg.b * bg_a + 127) / 255;
        const bg_u32: u32 = (bg_a << 24) | (bg_r << 16) | (bg_g << 8) | bg_b;
        const w = g.width;
        const h = g.height;

        if (!slot.valid) @memset(pixels[0 .. @as(usize, w) * h], bg_u32);

        var run_start: ?u32 = null;
        for (0..stripes) |si| {
            var sh: u64 = mix64(0x9e3779b97f4a7c15, bg_u32);
            for (g.stripe_lists_back.items[si].items) |qi| hashQuad(&sh, back[qi]);
            sh = mix64(sh, 0xaa);
            for (g.stripe_lists_front.items[si].items) |qi| hashQuad(&sh, front[qi]);
            sh = mix64(sh, 0xcc);
            for (g.stripe_lists_overlay.items[si].items) |qi| hashQuad(&sh, overlay[qi]);
            if (has_imgs) {
                sh = mix64(sh, 0x55);
                for (g.stripe_lists_img.items[si].items) |ii| {
                    hashImage(&sh, images[ii]);
                }
            }
            g.stripe_hashes.items[si] = sh;

            const dirty = !slot.valid or slot.stripe_hash[si] != sh;
            if (!dirty) {
                if (run_start) |rs| {
                    const y1: u32 = @intCast(@min(h, si * stripe_h));
                    try g.pending_damage.append(g.gpa, .{ .x = 0, .y = @intCast(rs), .w = @intCast(w), .h = @intCast(y1 - rs) });
                    run_start = null;
                }
                continue;
            }
            const was_valid = slot.valid;
            slot.stripe_hash[si] = sh;
            const sy0: u32 = @intCast(si * stripe_h);
            const sy1: u32 = @intCast(@min(h, (si + 1) * stripe_h));
            if (run_start == null) run_start = sy0;

            if (was_valid) @memset(pixels[sy0 * w .. sy1 * w], bg_u32);
            for (g.stripe_lists_back.items[si].items) |qi| g.blitQuad(pixels, w, sy0, sy1, back[qi], bg, bg_a, true);
            if (has_imgs) {
                for (g.stripe_lists_img.items[si].items) |ii| {
                    if (images[ii].z_index < 0) g.blitImage(pixels, w, sy0, sy1, images[ii]);
                }
            }
            for (g.stripe_lists_front.items[si].items) |qi| g.blitQuad(pixels, w, sy0, sy1, front[qi], bg, bg_a, false);
            if (has_imgs) {
                for (g.stripe_lists_img.items[si].items) |ii| {
                    if (images[ii].z_index >= 0) g.blitImage(pixels, w, sy0, sy1, images[ii]);
                }
            }
            for (g.stripe_lists_overlay.items[si].items) |qi| g.blitQuad(pixels, w, sy0, sy1, overlay[qi], bg, bg_a, false);
        }
        if (run_start) |rs| {
            try g.pending_damage.append(g.gpa, .{ .x = 0, .y = @intCast(rs), .w = @intCast(w), .h = @intCast(h - rs) });
        }
        slot.valid = true;

        if (g.log_timer) {
            const elapsed_us = (nowNs() - t0) / 1000;
            std.debug.print("frame rendered in {d} us (damage rects={d}, back={d}, front={d}, imgs={d})\n", .{
                elapsed_us, g.pending_damage.items.len, back.len, front.len, images.len,
            });
        }
    }

    inline fn blendChan(dst: u32, src: u32, a: u32) u32 {
        return ((dst * (255 - a) + src * a + 128) * 257) >> 16;
    }

    const srgb_to_lin: [256]u16 = blk: {
        @setEvalBranchQuota(10_000);
        var t: [256]u16 = undefined;
        t[0] = 0;
        for (1..256) |i| {
            const x: f64 = @as(f64, @floatFromInt(i)) / 255.0;
            t[i] = @intFromFloat(@round(@exp(@log(x) * 2.2) * 65535.0));
        }
        break :blk t;
    };

    const lin_to_srgb: [4096]u8 = blk: {
        @setEvalBranchQuota(50_000);
        var t: [4096]u8 = undefined;
        t[0] = 0;
        for (1..4096) |i| {
            const x: f64 = @as(f64, @floatFromInt(i)) / 4095.0;
            t[i] = @intFromFloat(@round(@exp(@log(x) * (1.0 / 2.2)) * 255.0));
        }
        break :blk t;
    };

    pub fn blendChanGamma(dst: u32, src: u32, a: u32) u32 {
        if (a == 0) return dst;
        if (a >= 255) return src;
        const dl: u64 = srgb_to_lin[@min(255, dst)];
        const sl: u64 = srgb_to_lin[@min(255, src)];
        const mix: u64 = (sl * a + dl * (255 - a) + 127) / 255;
        const idx: usize = @intCast(@min(4095, (mix * 4095 + 32767) / 65535));
        return lin_to_srgb[idx];
    }

    fn blitImage(g: *const ShmGpu, pixels: [*]u32, fb_w: u32, sy0: u32, sy1: u32, im: DrawImage) void {
        _ = g;
        if (im.dst_w <= 0 or im.dst_h <= 0 or im.img_w == 0 or im.img_h == 0) return;
        const x0 = @max(0, im.dst_x);
        const x1 = @min(@as(i32, @intCast(fb_w)), im.dst_x + im.dst_w);
        const y0 = @max(@as(i32, @intCast(sy0)), im.dst_y);
        const y1 = @min(@as(i32, @intCast(sy1)), im.dst_y + im.dst_h);
        if (x0 >= x1 or y0 >= y1) return;

        const sw = if (im.src_w > 0) @min(im.src_w, im.img_w -| im.src_x) else im.img_w -| im.src_x;
        const sh = if (im.src_h > 0) @min(im.src_h, im.img_h -| im.src_y) else im.img_h -| im.src_y;
        if (sw == 0 or sh == 0) return;

        var y: i32 = y0;
        while (y < y1) : (y += 1) {
            const sy = im.src_y + @as(u32, @intCast(@divTrunc(@as(i64, y - im.dst_y) * sh, im.dst_h)));
            if (sy >= im.img_h) continue;
            const row_px = pixels[@as(u32, @intCast(y)) * fb_w ..];
            var x: i32 = x0;
            while (x < x1) : (x += 1) {
                const sx = im.src_x + @as(u32, @intCast(@divTrunc(@as(i64, x - im.dst_x) * sw, im.dst_w)));
                if (sx >= im.img_w) continue;
                const si = (@as(usize, sy) * im.img_w + sx) * 4;
                if (si + 4 > im.rgba.len) continue;
                const sr: u32 = im.rgba[si];
                const sg: u32 = im.rgba[si + 1];
                const sb: u32 = im.rgba[si + 2];
                const sa: u32 = im.rgba[si + 3];
                if (sa == 0) continue;
                const ux: u32 = @intCast(x);
                if (sa == 255) {
                    row_px[ux] = 0xff000000 | (sr << 16) | (sg << 8) | sb;
                } else {
                    const d = row_px[ux];
                    const da = (d >> 24) & 0xff;
                    const rr = blendChan((d >> 16) & 0xff, sr, sa);
                    const rg = blendChan((d >> 8) & 0xff, sg, sa);
                    const rb = blendChan(d & 0xff, sb, sa);
                    const oa = sa + ((da * (255 - sa) + 127) / 255);
                    row_px[ux] = (oa << 24) | (rr << 16) | (rg << 8) | rb;
                }
            }
        }
    }

    fn blitQuad(g: *const ShmGpu, pixels: [*]u32, fb_w: u32, sy0: u32, sy1: u32, q: Quad, bg_col: Rgb, bg_a: u32, is_back: bool) void {
        const x0: i32 = @max(0, @as(i32, q.x));
        const x1: i32 = @min(@as(i32, @intCast(fb_w)), @as(i32, q.x) + @as(i32, q.w));
        const y0: i32 = @max(@as(i32, @intCast(sy0)), @as(i32, q.y));
        const y1: i32 = @min(@as(i32, @intCast(sy1)), @as(i32, q.y) + @as(i32, q.h));
        if (x0 >= x1 or y0 >= y1) return;

        const ux0: u32 = @intCast(x0);
        const ux1: u32 = @intCast(x1);
        const fg_r: u32 = q.color[0];
        const fg_g: u32 = q.color[1];
        const fg_b: u32 = q.color[2];
        const col_u32: u32 = 0xff000000 | (fg_r << 16) | (fg_g << 8) | fg_b;

        switch (q.kind) {
            .solid => {
                const qa: u32 = q.color[3];
                if (!is_back and qa < 255) {
                    if (qa == 0) return;
                    var y: u32 = @intCast(y0);
                    while (y < @as(u32, @intCast(y1))) : (y += 1) {
                        const row_px = pixels[y * fb_w ..];
                        var x: u32 = ux0;
                        while (x < ux1) : (x += 1) {
                            const d = row_px[x];
                            const da = (d >> 24) & 0xff;
                            const rr = blendChan((d >> 16) & 0xff, fg_r, qa);
                            const rg = blendChan((d >> 8) & 0xff, fg_g, qa);
                            const rb = blendChan(d & 0xff, fg_b, qa);
                            const oa = if (da == 255) 255 else qa + ((da * (255 - qa) + 127) / 255);
                            row_px[x] = (oa << 24) | (rr << 16) | (rg << 8) | rb;
                        }
                    }
                    return;
                }
                const translucent = bg_a < 255 and ((is_back and g.opacity_cells) or (fg_r == bg_col.r and fg_g == bg_col.g and fg_b == bg_col.b));
                const fill = if (translucent)
                    (bg_a << 24) | (((fg_r * bg_a + 127) / 255) << 16) | (((fg_g * bg_a + 127) / 255) << 8) | ((fg_b * bg_a + 127) / 255)
                else
                    col_u32;
                var y: u32 = @intCast(y0);
                while (y < @as(u32, @intCast(y1))) : (y += 1) {
                    @memset(pixels[y * fb_w + ux0 .. y * fb_w + ux1], fill);
                }
            },
            .glyph => {
                // Pre-clamp atlas bounds once so the inner pixel loop is branch-light and sequential.
                const tu0: i32 = @as(i32, q.u) + (x0 - @as(i32, q.x));
                const v0: i32 = @as(i32, q.v) + (y0 - @as(i32, q.y));
                if (tu0 >= atlas_size or v0 >= atlas_size) return;
                const draw_w: usize = @intCast(@min(x1 - x0, @as(i32, atlas_size) - tu0));
                const draw_h: usize = @intCast(@min(y1 - y0, @as(i32, atlas_size) - v0));
                if (draw_w == 0 or draw_h == 0) return;
                const ux0_i: usize = @intCast(x0);
                const uy0_i: usize = @intCast(y0);
                const au0: usize = @intCast(tu0);
                const av0: usize = @intCast(v0);
                if (bg_a == 255 and !g.gamma_blending and g.contrast_identity) {
                    for (0..draw_h) |ry| {
                        const dst = pixels[(uy0_i + ry) * fb_w + ux0_i ..][0..draw_w];
                        const src = g.atlas[((av0 + ry) * atlas_size + au0) * 4 ..][0 .. draw_w * 4];
                        for (0..draw_w) |rx| {
                            const si = rx * 4;
                            const ar: u32 = src[si];
                            const ag: u32 = src[si + 1];
                            const ab: u32 = src[si + 2];
                            if ((ar | ag | ab) == 0) continue;
                            if (ar == 255 and ag == 255 and ab == 255) {
                                dst[rx] = col_u32;
                            } else {
                                const d = dst[rx];
                                const rr = blendChan((d >> 16) & 0xff, fg_r, ar);
                                const rg = blendChan((d >> 8) & 0xff, fg_g, ag);
                                const rb = blendChan(d & 0xff, fg_b, ab);
                                dst[rx] = 0xff000000 | (rr << 16) | (rg << 8) | rb;
                            }
                        }
                    }
                } else {
                    const use_gamma = g.gamma_blending;
                    const use_contrast = !g.contrast_identity;
                    for (0..draw_h) |ry| {
                        const dst = pixels[(uy0_i + ry) * fb_w + ux0_i ..][0..draw_w];
                        const src = g.atlas[((av0 + ry) * atlas_size + au0) * 4 ..][0 .. draw_w * 4];
                        for (0..draw_w) |rx| {
                            const si = rx * 4;
                            const ar: u32 = if (use_contrast) g.contrast_lut[src[si]] else src[si];
                            const ag: u32 = if (use_contrast) g.contrast_lut[src[si + 1]] else src[si + 1];
                            const ab: u32 = if (use_contrast) g.contrast_lut[src[si + 2]] else src[si + 2];
                            if ((ar | ag | ab) == 0) continue;
                            if (ar == 255 and ag == 255 and ab == 255) {
                                dst[rx] = col_u32;
                            } else {
                                const d = dst[rx];
                                const da = (d >> 24) & 0xff;
                                const amax = @max(ar, @max(ag, ab));
                                const rr = if (use_gamma) blendChanGamma((d >> 16) & 0xff, fg_r, ar) else blendChan((d >> 16) & 0xff, fg_r, ar);
                                const rg = if (use_gamma) blendChanGamma((d >> 8) & 0xff, fg_g, ag) else blendChan((d >> 8) & 0xff, fg_g, ag);
                                const rb = if (use_gamma) blendChanGamma(d & 0xff, fg_b, ab) else blendChan(d & 0xff, fg_b, ab);
                                const oa = if (da == 255) 255 else amax + ((da * (255 - amax) + 127) / 255);
                                dst[rx] = (oa << 24) | (rr << 16) | (rg << 8) | rb;
                            }
                        }
                    }
                }
            },
            .color_glyph => {
                var y: i32 = y0;
                while (y < y1) : (y += 1) {
                    const v: u32 = @intCast(@as(i32, q.v) + (y - @as(i32, q.y)));
                    if (v >= atlas_size) continue;
                    const row_px = pixels[@as(u32, @intCast(y)) * fb_w ..];
                    var x: i32 = x0;
                    while (x < x1) : (x += 1) {
                        const u: u32 = @intCast(@as(i32, q.u) + (x - @as(i32, q.x)));
                        if (u >= atlas_size) continue;
                        const ai = (v * atlas_size + u) * 4;
                        const sr: u32 = g.atlas[ai];
                        const sg: u32 = g.atlas[ai + 1];
                        const sb: u32 = g.atlas[ai + 2];
                        const sa: u32 = g.atlas[ai + 3];
                        if (sa == 0) continue;
                        const ux: u32 = @intCast(x);
                        if (sa == 255) {
                            row_px[ux] = 0xff000000 | (sr << 16) | (sg << 8) | sb;
                        } else {
                            const d = row_px[ux];
                            const da = (d >> 24) & 0xff;
                            const rr = if (g.gamma_blending) blendChanGamma((d >> 16) & 0xff, sr, sa) else blendChan((d >> 16) & 0xff, sr, sa);
                            const rg = if (g.gamma_blending) blendChanGamma((d >> 8) & 0xff, sg, sa) else blendChan((d >> 8) & 0xff, sg, sa);
                            const rb = if (g.gamma_blending) blendChanGamma(d & 0xff, sb, sa) else blendChan(d & 0xff, sb, sa);
                            const oa = sa + ((da * (255 - sa) + 127) / 255);
                            row_px[ux] = (oa << 24) | (rr << 16) | (rg << 8) | rb;
                        }
                    }
                }
            },
            .dashed => {
                const period: i32 = @max(2, q.period);
                const half = @divTrunc(period, 2);
                var y: u32 = @intCast(y0);
                while (y < @as(u32, @intCast(y1))) : (y += 1) {
                    const row_px = pixels[y * fb_w ..];
                    var x: i32 = x0;
                    while (x < x1) : (x += 1) {
                        if (@mod(x, period) < half) row_px[@intCast(x)] = col_u32;
                    }
                }
            },
            .curly => {
                const h_f: f32 = @floatFromInt(@max(1, q.h));
                const mid = h_f * 0.5;
                const thick = @max(1.0, h_f * 0.2);
                const period: f32 = @floatFromInt(@max(2, q.period));
                var y: i32 = y0;
                while (y < y1) : (y += 1) {
                    const ly: f32 = @floatFromInt(y - @as(i32, q.y));
                    const row_px = pixels[@as(u32, @intCast(y)) * fb_w ..];
                    var x: i32 = x0;
                    while (x < x1) : (x += 1) {
                        const wave = mid + (mid - thick) * @sin(@as(f32, @floatFromInt(x)) * 6.2831853 / period);
                        const cov = std.math.clamp(thick * 0.5 + 0.5 - @abs(ly - wave), 0.0, 1.0);
                        if (cov <= 0.0) continue;
                        const ux: u32 = @intCast(x);
                        if (cov >= 1.0) {
                            row_px[ux] = col_u32;
                        } else {
                            const a: u32 = @intFromFloat(cov * 255.0);
                            const d = row_px[ux];
                            const da = (d >> 24) & 0xff;
                            const rr = blendChan((d >> 16) & 0xff, fg_r, a);
                            const rg = blendChan((d >> 8) & 0xff, fg_g, a);
                            const rb = blendChan(d & 0xff, fg_b, a);
                            const oa = if (da == 255) 255 else a + ((da * (255 - a) + 127) / 255);
                            row_px[ux] = (oa << 24) | (rr << 16) | (rg << 8) | rb;
                        }
                    }
                }
            },
        }
    }
};

test "gamma-correct blending matches expected sRGB mid-tone" {
    try std.testing.expectEqual(@as(u32, 0), ShmGpu.blendChanGamma(0, 255, 0));
    try std.testing.expectEqual(@as(u32, 255), ShmGpu.blendChanGamma(0, 255, 255));
    const mid = ShmGpu.blendChanGamma(0, 255, 128);
    try std.testing.expect(mid >= 182 and mid <= 190);
}

test "translucent solid front quad blends over background" {
    var pixels: [16]u32 = @splat(0xff181818);
    const dummy: ShmGpu = .{
        .gpa = std.testing.allocator,
        .shm = undefined,
        .width = 4,
        .height = 4,
        .atlas = &.{},
    };
    const q: Quad = .{ .x = 0, .y = 0, .w = 4, .h = 4, .kind = .solid, .color = .{ 255, 255, 255, 96 } };
    dummy.blitQuad(&pixels, 4, 0, 4, q, .{ .r = 0x18, .g = 0x18, .b = 0x18 }, 255, false);
    for (pixels) |px| {
        const a = (px >> 24) & 0xff;
        const r = (px >> 16) & 0xff;
        const g = (px >> 8) & 0xff;
        const b = px & 0xff;
        try std.testing.expectEqual(@as(u32, 0xff), a);
        try std.testing.expect(r > 0x18 and r < 0xff);
        try std.testing.expectEqual(r, g);
        try std.testing.expectEqual(r, b);
        try std.testing.expect(r >= 105 and r <= 116);
    }
}

test "computeContrastLut properties and full contrast x gamma_blending x antialias x theme matrix" {
    const id = computeContrastLut(1.0);
    for (0..256) |i| try std.testing.expectEqual(@as(u8, @intCast(i)), id[i]);

    const lo = computeContrastLut(0.5);
    const hi = computeContrastLut(2.0);
    try std.testing.expectEqual(@as(u8, 0), lo[0]);
    try std.testing.expectEqual(@as(u8, 255), lo[255]);
    try std.testing.expectEqual(@as(u8, 0), hi[0]);
    try std.testing.expectEqual(@as(u8, 255), hi[255]);
    try std.testing.expect(lo[128] < id[128] and id[128] < hi[128]);
    for (1..256) |i| {
        try std.testing.expect(lo[i] >= lo[i - 1]);
        try std.testing.expect(hi[i] >= hi[i - 1]);
    }

    // Allocate a temporary atlas slice via mmap (same layout as ShmGpu.init) so blitQuad reads valid pixels.
    const atlas_bytes: usize = atlas_size * atlas_size * 4;
    const map_rc = linux.mmap(null, atlas_bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(map_rc));
    const atlas_ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(map_rc);
    defer _ = linux.munmap(atlas_ptr, atlas_bytes);
    const atlas = atlas_ptr[0..atlas_bytes];

    // Pixel 0: LCD [64, 128, 192, 255]
    atlas[0..4].* = .{ 64, 128, 192, 255 };
    // Pixel 1: Grayscale [128, 128, 128, 255]
    atlas[4..8].* = .{ 128, 128, 128, 255 };
    // Pixel 2: Mono 0
    atlas[8..12].* = .{ 0, 0, 0, 255 };
    // Pixel 3: Mono 255
    atlas[12..16].* = .{ 255, 255, 255, 255 };
    // Pixel 4: Color emoji RGBA [100, 150, 200, 180]
    atlas[16..20].* = .{ 100, 150, 200, 180 };

    const themes = [_]struct { bg: Rgb, fg: Rgb, dark: bool }{
        .{ .bg = .{ .r = 0x18, .g = 0x18, .b = 0x18 }, .fg = .{ .r = 0xd8, .g = 0xd8, .b = 0xd8 }, .dark = true },
        .{ .bg = .{ .r = 0xf7, .g = 0xf7, .b = 0xf7 }, .fg = .{ .r = 0x1e, .g = 0x1e, .b = 0x2e }, .dark = false },
    };
    const contrasts = [_]f32{ 0.5, 1.0, 2.0 };

    for (themes) |th| {
        const bg_u32: u32 = 0xff000000 | (@as(u32, th.bg.r) << 16) | (@as(u32, th.bg.g) << 8) | th.bg.b;
        const fg_u32: u32 = 0xff000000 | (@as(u32, th.fg.r) << 16) | (@as(u32, th.fg.g) << 8) | th.fg.b;
        for ([_]bool{ false, true }) |gamma| {
            var gray_vals: [3]u32 = undefined;
            var color_ref: ?u32 = null;
            for (contrasts, 0..) |ct, ci| {
                var gpu: ShmGpu = .{
                    .gpa = std.testing.allocator,
                    .shm = undefined,
                    .width = 5,
                    .height = 1,
                    .atlas = atlas,
                };
                gpu.setGammaBlending(gamma);
                gpu.setTextContrast(ct);

                var pixels: [5]u32 = @splat(bg_u32);
                const gq: Quad = .{ .x = 0, .y = 0, .w = 4, .h = 1, .u = 0, .v = 0, .kind = .glyph, .color = .{ th.fg.r, th.fg.g, th.fg.b, 255 } };
                gpu.blitQuad(&pixels, 5, 0, 1, gq, th.bg, 255, false);

                // LCD pixel produces distinct channels
                const lcd = pixels[0];
                try std.testing.expect(((lcd >> 16) & 0xff) != (lcd & 0xff));

                // Grayscale pixel stays neutral
                const gr = (pixels[1] >> 16) & 0xff;
                const gg = (pixels[1] >> 8) & 0xff;
                const gb = pixels[1] & 0xff;
                try std.testing.expectEqual(gr, gg);
                if (th.dark) try std.testing.expectEqual(gr, gb);
                gray_vals[ci] = gg;

                // Monochrome endpoints are invariant
                try std.testing.expectEqual(bg_u32, pixels[2]);
                try std.testing.expectEqual(fg_u32, pixels[3]);

                // Color emoji is invariant under contrast
                const cq: Quad = .{ .x = 4, .y = 0, .w = 1, .h = 1, .u = 4, .v = 0, .kind = .color_glyph, .color = .{ 255, 255, 255, 255 } };
                gpu.blitQuad(&pixels, 5, 0, 1, cq, th.bg, 255, false);
                if (color_ref) |ref| {
                    try std.testing.expectEqual(ref, pixels[4]);
                } else {
                    color_ref = pixels[4];
                }
            }
            if (th.dark) {
                try std.testing.expect(gray_vals[0] < gray_vals[1] and gray_vals[1] < gray_vals[2]);
            } else {
                try std.testing.expect(gray_vals[0] > gray_vals[1] and gray_vals[1] > gray_vals[2]);
            }
        }
    }
}

test "SHM stripe hash tracks image crop and stacking order" {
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
        .z_index = -1,
    };
    var original: u64 = 0;
    ShmGpu.hashImage(&original, image);
    inline for (.{ "src_x", "src_y", "src_w", "src_h", "z_index" }) |field| {
        var changed = image;
        @field(changed, field) += 1;
        var hash: u64 = 0;
        ShmGpu.hashImage(&hash, changed);
        try std.testing.expect(hash != original);
    }
}
