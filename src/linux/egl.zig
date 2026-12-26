//! Optional Wayland EGL / OpenGL ES 2.0 renderer backend with RGBA glyph atlas
//! and cached image textures for Kitty Graphics / Sixel.
const std = @import("std");
const c = @import("c");
const core = @import("core");
const render = @import("render");
const shm = @import("shm.zig");
const Rgb = core.palette.Rgb;
const Quad = render.Quad;
const atlas_size = render.atlas_size;

const Vertex = extern struct {
    x: i16,
    y: i16,
    u: u16,
    v: u16,
    r: u8,
    g: u8,
    b: u8,
    a: u8,
    kind: u8,
    period: u8,
    _pad: u16 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Vertex) == 16);
}

const TexEntry = struct {
    tex: c.GLuint,
    gen: u64,
    last_use: u64,
};

const quad_vs =
    \\attribute vec2 aPos;
    \\attribute vec2 aUv;
    \\attribute vec4 aCol;
    \\attribute vec2 aMeta;
    \\uniform vec2 uInvSize;
    \\varying vec2 vUv;
    \\varying vec4 vCol;
    \\varying vec2 vMeta;
    \\varying vec2 vLocal;
    \\void main() {
    \\    vec2 ndc = vec2(aPos.x * uInvSize.x * 2.0 - 1.0, 1.0 - aPos.y * uInvSize.y * 2.0);
    \\    gl_Position = vec4(ndc, 0.0, 1.0);
    \\    vUv = aUv / 2048.0;
    \\    vCol = aCol;
    \\    vMeta = aMeta;
    \\    vLocal = aPos;
    \\}
;

const quad_fs =
    \\precision mediump float;
    \\uniform sampler2D uAtlas;
    \\uniform float uGamma;
    \\uniform float uContrast;
    \\varying vec2 vUv;
    \\varying vec4 vCol;
    \\varying vec2 vMeta;
    \\varying vec2 vLocal;
    \\void main() {
    \\    float k = vMeta.x;
    \\    if (k < 0.5) {
    \\        // solid (premultiplied alpha)
    \\        gl_FragColor = vec4(vCol.rgb * vCol.a, vCol.a);
    \\    } else if (k < 1.5) {
    \\        // LCD/gray glyph coverage
    \\        vec3 cov = texture2D(uAtlas, vUv).rgb;
    \\        float a = clamp(max(cov.r, max(cov.g, cov.b)), 0.0, 1.0);
    \\        if (a > 0.0 && a < 1.0) {
    \\            a = pow(a, 1.0 / max(0.1, uContrast));
    \\            if (uGamma > 0.5) {
    \\                float lum = dot(vCol.rgb, vec3(0.299, 0.587, 0.114));
    \\                a = pow(a, mix(0.65, 1.0, lum * 0.5));
    \\            }
    \\        }
    \\        a *= vCol.a;
    \\        gl_FragColor = vec4(vCol.rgb * a, a);
    \\    } else if (k < 3.5) {
    \\        // dashed / curly fallback
    \\        float p = max(2.0, vMeta.y);
    \\        float keep = fract(vLocal.x / p) < 0.5 ? 1.0 : 0.0;
    \\        float a = vCol.a * keep;
    \\        gl_FragColor = vec4(vCol.rgb * a, a);
    \\    } else {
    \\        // color RGBA glyph (emoji)
    \\        vec4 px = texture2D(uAtlas, vUv);
    \\        gl_FragColor = vec4(px.rgb * px.a, px.a);
    \\    }
    \\}
;

const img_vs =
    \\attribute vec2 aPos;
    \\attribute vec2 aUv;
    \\uniform vec2 uInvSize;
    \\varying vec2 vUv;
    \\void main() {
    \\    gl_Position = vec4(aPos.x * uInvSize.x * 2.0 - 1.0, 1.0 - aPos.y * uInvSize.y * 2.0, 0.0, 1.0);
    \\    vUv = aUv;
    \\}
;

const img_fs =
    \\precision mediump float;
    \\uniform sampler2D uTex;
    \\varying vec2 vUv;
    \\void main() {
    \\    vec4 px = texture2D(uTex, vUv);
    \\    gl_FragColor = vec4(px.rgb * px.a, px.a);
    \\}
;

fn compileShader(kind: c.GLenum, src: [*:0]const u8) !c.GLuint {
    const sh = c.glCreateShader(kind);
    var ptr: [1][*c]const u8 = .{src};
    c.glShaderSource(sh, 1, &ptr, null);
    c.glCompileShader(sh);
    var ok: c.GLint = 0;
    c.glGetShaderiv(sh, c.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        c.glDeleteShader(sh);
        return error.ShaderCompile;
    }
    return sh;
}

fn linkProgram(vs_src: [*:0]const u8, fs_src: [*:0]const u8) !c.GLuint {
    const vs = try compileShader(c.GL_VERTEX_SHADER, vs_src);
    defer c.glDeleteShader(vs);
    const fs = try compileShader(c.GL_FRAGMENT_SHADER, fs_src);
    defer c.glDeleteShader(fs);
    const prog = c.glCreateProgram();
    c.glAttachShader(prog, vs);
    c.glAttachShader(prog, fs);
    c.glLinkProgram(prog);
    var ok: c.GLint = 0;
    c.glGetProgramiv(prog, c.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        c.glDeleteProgram(prog);
        return error.ProgramLink;
    }
    return prog;
}

pub const EglGpu = struct {
    gpa: std.mem.Allocator,
    egl_dpy: c.EGLDisplay,
    egl_ctx: c.EGLContext,
    egl_cfg: c.EGLConfig,
    egl_surf: c.EGLSurface,
    wl_egl_win: *c.wl_egl_window,
    width: u32,
    height: u32,
    opacity: f32 = 1.0,
    opacity_cells: bool = false,
    gamma_blending: bool = false,
    text_contrast: f32 = 1.0,
    pending_damage: std.ArrayList(shm.DamageRect) = .empty,

    quad_prog: c.GLuint,
    quad_inv: c.GLint,
    quad_atlas_loc: c.GLint,
    quad_gamma_loc: c.GLint,
    quad_contrast_loc: c.GLint,
    a_pos: c.GLint,
    a_uv: c.GLint,
    a_col: c.GLint,
    a_meta: c.GLint,

    img_prog: c.GLuint,
    img_inv: c.GLint,
    img_tex_loc: c.GLint,
    ia_pos: c.GLint,
    ia_uv: c.GLint,

    atlas_tex: c.GLuint,
    vbo: c.GLuint,
    verts: std.ArrayList(Vertex) = .empty,
    img_texs: std.AutoHashMapUnmanaged(u32, TexEntry) = .empty,
    frame_seq: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, wl_dpy: *c.wl_display, wl_surf: *c.wl_surface, width: u32, height: u32) !EglGpu {
        const dpy = c.eglGetDisplay(@ptrCast(wl_dpy));
        if (dpy == null) return error.EglDisplay;
        var maj: c.EGLint = 0;
        var min: c.EGLint = 0;
        if (c.eglInitialize(dpy, &maj, &min) == c.EGL_FALSE) return error.EglInit;
        if (c.eglBindAPI(c.EGL_OPENGL_ES_API) == c.EGL_FALSE) return error.EglApi;

        const cfg_attribs = [_]c.EGLint{
            c.EGL_SURFACE_TYPE,    c.EGL_WINDOW_BIT,
            c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_ES2_BIT,
            c.EGL_RED_SIZE,        8,
            c.EGL_GREEN_SIZE,      8,
            c.EGL_BLUE_SIZE,       8,
            c.EGL_ALPHA_SIZE,      8,
            c.EGL_NONE,
        };
        var cfg: c.EGLConfig = null;
        var ncfg: c.EGLint = 0;
        if (c.eglChooseConfig(dpy, &cfg_attribs, &cfg, 1, &ncfg) == c.EGL_FALSE or ncfg == 0) {
            return error.EglConfig;
        }

        const ctx_attribs = [_]c.EGLint{ c.EGL_CONTEXT_CLIENT_VERSION, 2, c.EGL_NONE };
        const ctx = c.eglCreateContext(dpy, cfg, null, &ctx_attribs);
        if (ctx == null) return error.EglContext;
        errdefer _ = c.eglDestroyContext(dpy, ctx);

        const nw = @max(1, width);
        const nh = @max(1, height);
        const ew = c.wl_egl_window_create(wl_surf, @intCast(nw), @intCast(nh)) orelse return error.EglWindow;
        errdefer c.wl_egl_window_destroy(ew);

        const surf = c.eglCreateWindowSurface(dpy, cfg, ew, null);
        if (surf == null) return error.EglSurface;
        errdefer _ = c.eglDestroySurface(dpy, surf);

        if (c.eglMakeCurrent(dpy, surf, surf, ctx) == c.EGL_FALSE) return error.EglMakeCurrent;
        _ = c.eglSwapInterval(dpy, 0);

        const qprog = try linkProgram(quad_vs, quad_fs);
        const iprog = try linkProgram(img_vs, img_fs);

        var atlas: c.GLuint = 0;
        c.glGenTextures(1, &atlas);
        c.glBindTexture(c.GL_TEXTURE_2D, atlas);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, atlas_size, atlas_size, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);

        var vbo: c.GLuint = 0;
        c.glGenBuffers(1, &vbo);

        return .{
            .gpa = gpa,
            .egl_dpy = dpy,
            .egl_ctx = ctx,
            .egl_cfg = cfg,
            .egl_surf = surf,
            .wl_egl_win = ew,
            .width = nw,
            .height = nh,
            .quad_prog = qprog,
            .quad_inv = c.glGetUniformLocation(qprog, "uInvSize"),
            .quad_atlas_loc = c.glGetUniformLocation(qprog, "uAtlas"),
            .quad_gamma_loc = c.glGetUniformLocation(qprog, "uGamma"),
            .quad_contrast_loc = c.glGetUniformLocation(qprog, "uContrast"),
            .a_pos = c.glGetAttribLocation(qprog, "aPos"),
            .a_uv = c.glGetAttribLocation(qprog, "aUv"),
            .a_col = c.glGetAttribLocation(qprog, "aCol"),
            .a_meta = c.glGetAttribLocation(qprog, "aMeta"),
            .img_prog = iprog,
            .img_inv = c.glGetUniformLocation(iprog, "uInvSize"),
            .img_tex_loc = c.glGetUniformLocation(iprog, "uTex"),
            .ia_pos = c.glGetAttribLocation(iprog, "aPos"),
            .ia_uv = c.glGetAttribLocation(iprog, "aUv"),
            .atlas_tex = atlas,
            .vbo = vbo,
        };
    }

    pub fn deinit(g: *EglGpu) void {
        _ = c.eglMakeCurrent(g.egl_dpy, g.egl_surf, g.egl_surf, g.egl_ctx);
        var it = g.img_texs.valueIterator();
        while (it.next()) |e| c.glDeleteTextures(1, &e.tex);
        g.img_texs.deinit(g.gpa);
        g.verts.deinit(g.gpa);
        g.pending_damage.deinit(g.gpa);
        c.glDeleteBuffers(1, &g.vbo);
        c.glDeleteTextures(1, &g.atlas_tex);
        c.glDeleteProgram(g.quad_prog);
        c.glDeleteProgram(g.img_prog);
        _ = c.eglMakeCurrent(g.egl_dpy, null, null, null);
        _ = c.eglDestroySurface(g.egl_dpy, g.egl_surf);
        c.wl_egl_window_destroy(g.wl_egl_win);
        _ = c.eglDestroyContext(g.egl_dpy, g.egl_ctx);
    }

    pub fn setOpacity(g: *EglGpu, opacity: f32, opacity_cells: bool) void {
        g.opacity = std.math.clamp(opacity, 0.0, 1.0);
        g.opacity_cells = opacity_cells;
    }

    pub fn setGammaBlending(g: *EglGpu, enabled: bool) void {
        g.gamma_blending = enabled;
    }

    pub fn setTextContrast(g: *EglGpu, contrast: f32) void {
        g.text_contrast = std.math.clamp(contrast, 0.1, 4.0);
    }

    pub fn resize(g: *EglGpu, w: u32, h: u32) !void {
        const nw = @max(1, w);
        const nh = @max(1, h);
        if (nw == g.width and nh == g.height) return;
        g.width = nw;
        g.height = nh;
        c.wl_egl_window_resize(g.wl_egl_win, @intCast(nw), @intCast(nh), 0, 0);
    }

    pub fn upload(g: *EglGpu, x: u32, y: u32, w: u32, h: u32, rgba: []const u8) void {
        _ = c.eglMakeCurrent(g.egl_dpy, g.egl_surf, g.egl_surf, g.egl_ctx);
        c.glBindTexture(c.GL_TEXTURE_2D, g.atlas_tex);
        c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, @intCast(x), @intCast(y), @intCast(w), @intCast(h), c.GL_RGBA, c.GL_UNSIGNED_BYTE, rgba.ptr);
    }

    fn appendQuads(g: *EglGpu, list: []const Quad, bg: Rgb, is_back: bool) !void {
        const op_u8: u8 = @intFromFloat(@round(g.opacity * 255.0));
        for (list) |q| {
            if (q.w == 0 or q.h == 0) continue;
            const x0: i16 = q.x;
            const y0: i16 = q.y;
            const x1: i16 = q.x +% @as(i16, @intCast(q.w));
            const y1: i16 = q.y +% @as(i16, @intCast(q.h));
            const tu0: u16 = q.u;
            const v0: u16 = q.v;
            const tu1: u16 = q.u + q.w;
            const v1: u16 = q.v + q.h;
            const is_bg_solid = q.kind == .solid and ((is_back and g.opacity_cells) or (q.color[0] == bg.r and q.color[1] == bg.g and q.color[2] == bg.b));
            const a: u8 = if (is_bg_solid) op_u8 else q.color[3];
            const k: u8 = @intCast(@intFromEnum(q.kind));
            const p: u8 = @intCast(@min(q.period, 255));
            const v_tl: Vertex = .{ .x = x0, .y = y0, .u = tu0, .v = v0, .r = q.color[0], .g = q.color[1], .b = q.color[2], .a = a, .kind = k, .period = p };
            const v_tr: Vertex = .{ .x = x1, .y = y0, .u = tu1, .v = v0, .r = q.color[0], .g = q.color[1], .b = q.color[2], .a = a, .kind = k, .period = p };
            const v_bl: Vertex = .{ .x = x0, .y = y1, .u = tu0, .v = v1, .r = q.color[0], .g = q.color[1], .b = q.color[2], .a = a, .kind = k, .period = p };
            const v_br: Vertex = .{ .x = x1, .y = y1, .u = tu1, .v = v1, .r = q.color[0], .g = q.color[1], .b = q.color[2], .a = a, .kind = k, .period = p };
            try g.verts.appendSlice(g.gpa, &.{ v_tl, v_tr, v_bl, v_tr, v_br, v_bl });
        }
    }

    fn flushQuads(g: *EglGpu) void {
        if (g.verts.items.len == 0) return;
        c.glUseProgram(g.quad_prog);
        c.glUniform2f(g.quad_inv, 1.0 / @as(f32, @floatFromInt(g.width)), 1.0 / @as(f32, @floatFromInt(g.height)));
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, g.atlas_tex);
        c.glUniform1i(g.quad_atlas_loc, 0);
        c.glUniform1f(g.quad_gamma_loc, if (g.gamma_blending) 1.0 else 0.0);
        c.glUniform1f(g.quad_contrast_loc, g.text_contrast);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, g.vbo);
        const bytes = std.mem.sliceAsBytes(g.verts.items);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(bytes.len), bytes.ptr, c.GL_STREAM_DRAW);
        const stride: c.GLsizei = @sizeOf(Vertex);
        c.glEnableVertexAttribArray(@intCast(g.a_pos));
        c.glEnableVertexAttribArray(@intCast(g.a_uv));
        c.glEnableVertexAttribArray(@intCast(g.a_col));
        c.glEnableVertexAttribArray(@intCast(g.a_meta));
        c.glVertexAttribPointer(@intCast(g.a_pos), 2, c.GL_SHORT, c.GL_FALSE, stride, @ptrFromInt(0));
        c.glVertexAttribPointer(@intCast(g.a_uv), 2, c.GL_UNSIGNED_SHORT, c.GL_FALSE, stride, @ptrFromInt(4));
        c.glVertexAttribPointer(@intCast(g.a_col), 4, c.GL_UNSIGNED_BYTE, c.GL_TRUE, stride, @ptrFromInt(8));
        c.glVertexAttribPointer(@intCast(g.a_meta), 2, c.GL_UNSIGNED_BYTE, c.GL_FALSE, stride, @ptrFromInt(12));
        c.glDrawArrays(c.GL_TRIANGLES, 0, @intCast(g.verts.items.len));
        g.verts.clearRetainingCapacity();
    }

    fn drawImage(g: *EglGpu, im: shm.DrawImage) void {
        if (im.dst_w <= 0 or im.dst_h <= 0 or im.img_w == 0 or im.img_h == 0) return;
        const entry = g.img_texs.getPtr(im.id) orelse blk: {
            var tex: c.GLuint = 0;
            c.glGenTextures(1, &tex);
            c.glBindTexture(c.GL_TEXTURE_2D, tex);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, @intCast(im.img_w), @intCast(im.img_h), 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, im.rgba.ptr);
            g.img_texs.put(g.gpa, im.id, .{ .tex = tex, .gen = im.gen, .last_use = g.frame_seq }) catch return;
            break :blk g.img_texs.getPtr(im.id).?;
        };
        if (entry.gen != im.gen) {
            c.glBindTexture(c.GL_TEXTURE_2D, entry.tex);
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, @intCast(im.img_w), @intCast(im.img_h), 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, im.rgba.ptr);
            entry.gen = im.gen;
        }
        entry.last_use = g.frame_seq;

        const sw: f32 = @floatFromInt(if (im.src_w > 0) im.src_w else im.img_w -| im.src_x);
        const sh: f32 = @floatFromInt(if (im.src_h > 0) im.src_h else im.img_h -| im.src_y);
        const tu0: f32 = @as(f32, @floatFromInt(im.src_x)) / @as(f32, @floatFromInt(im.img_w));
        const v0: f32 = @as(f32, @floatFromInt(im.src_y)) / @as(f32, @floatFromInt(im.img_h));
        const tu1: f32 = tu0 + sw / @as(f32, @floatFromInt(im.img_w));
        const v1: f32 = v0 + sh / @as(f32, @floatFromInt(im.img_h));
        const x0: f32 = @floatFromInt(im.dst_x);
        const y0: f32 = @floatFromInt(im.dst_y);
        const x1: f32 = x0 + @as(f32, @floatFromInt(im.dst_w));
        const y1: f32 = y0 + @as(f32, @floatFromInt(im.dst_h));
        const data = [_]f32{
            x0, y0, tu0, v0, x1, y0, tu1, v0, x0, y1, tu0, v1,
            x1, y0, tu1, v0, x1, y1, tu1, v1, x0, y1, tu0, v1,
        };
        c.glUseProgram(g.img_prog);
        c.glUniform2f(g.img_inv, 1.0 / @as(f32, @floatFromInt(g.width)), 1.0 / @as(f32, @floatFromInt(g.height)));
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, entry.tex);
        c.glUniform1i(g.img_tex_loc, 0);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, g.vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(data)), &data, c.GL_STREAM_DRAW);
        c.glEnableVertexAttribArray(@intCast(g.ia_pos));
        c.glEnableVertexAttribArray(@intCast(g.ia_uv));
        c.glVertexAttribPointer(@intCast(g.ia_pos), 2, c.GL_FLOAT, c.GL_FALSE, 16, @ptrFromInt(0));
        c.glVertexAttribPointer(@intCast(g.ia_uv), 2, c.GL_FLOAT, c.GL_FALSE, 16, @ptrFromInt(8));
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
    }

    pub fn present(g: *EglGpu, bg: Rgb, back: []const Quad, front: []const Quad) !void {
        return g.presentWithImages(bg, back, front, &.{});
    }

    pub fn presentWithImages(g: *EglGpu, bg: Rgb, back: []const Quad, front: []const Quad, images: []const shm.DrawImage) !void {
        g.frame_seq +%= 1;
        _ = c.eglMakeCurrent(g.egl_dpy, g.egl_surf, g.egl_surf, g.egl_ctx);
        c.glViewport(0, 0, @intCast(g.width), @intCast(g.height));
        const a = g.opacity;
        c.glClearColor(
            (@as(f32, @floatFromInt(bg.r)) / 255.0) * a,
            (@as(f32, @floatFromInt(bg.g)) / 255.0) * a,
            (@as(f32, @floatFromInt(bg.b)) / 255.0) * a,
            a,
        );
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);

        g.verts.clearRetainingCapacity();
        try g.appendQuads(back, bg, true);
        g.flushQuads();
        for (images) |im| if (im.z_index < 0) g.drawImage(im);
        try g.appendQuads(front, bg, false);
        g.flushQuads();
        for (images) |im| if (im.z_index >= 0) g.drawImage(im);

        _ = c.eglSwapBuffers(g.egl_dpy, g.egl_surf);
    }
};
