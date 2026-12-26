//! OpenGL 3.3 Core (WGL) renderer backend for Windows: instanced quad draw calls
//! with dual-source ClearType blending, gamma/contrast tuning, and cached
//! image textures for Kitty Graphics / Sixel.
const std = @import("std");
const c = @import("c");
const render = @import("render");
const gpu_mod = @import("gpu.zig");
const Quad = render.Quad;
const DrawImage = gpu_mod.DrawImage;
const Rgb = @import("core").palette.Rgb;
const atlas_size = render.atlas_size;

const GL_ARRAY_BUFFER: c.GLenum = 0x8892;
const GL_STREAM_DRAW: c.GLenum = 0x88E0;
const GL_VERTEX_SHADER: c.GLenum = 0x8B31;
const GL_FRAGMENT_SHADER: c.GLenum = 0x8B30;
const GL_COMPILE_STATUS: c.GLenum = 0x8B81;
const GL_LINK_STATUS: c.GLenum = 0x8B82;
const GL_CLAMP_TO_EDGE: c.GLint = 0x812F;
const GL_TEXTURE0: c.GLenum = 0x84C0;
const GL_SRC1_COLOR: c.GLenum = 0x88F9;
const GL_ONE_MINUS_SRC1_COLOR: c.GLenum = 0x88FA;

const WGL_CONTEXT_MAJOR_VERSION_ARB: c_int = 0x2091;
const WGL_CONTEXT_MINOR_VERSION_ARB: c_int = 0x2092;
const WGL_CONTEXT_PROFILE_MASK_ARB: c_int = 0x9126;
const WGL_CONTEXT_CORE_PROFILE_BIT_ARB: c_int = 0x00000001;

const TexEntry = struct {
    tex: c.GLuint,
    gen: u64,
    w: u32,
    h: u32,
    last_use: u64,
};

const vert_src: [*:0]const u8 =
    \\#version 330 core
    \\uniform vec2 u_inv_size;
    \\layout(location = 0) in ivec2 a_pos;
    \\layout(location = 1) in uvec2 a_size;
    \\layout(location = 2) in uvec2 a_uv;
    \\layout(location = 3) in uvec2 a_kind;
    \\layout(location = 4) in vec4 a_color;
    \\out vec2 v_uv;
    \\out vec2 v_local;
    \\flat out uvec2 v_kind;
    \\flat out vec2 v_size;
    \\flat out vec4 v_color;
    \\void main() {
    \\    vec2 corner = vec2(float(gl_VertexID & 1), float(gl_VertexID >> 1));
    \\    vec2 p = vec2(a_pos) + corner * vec2(a_size);
    \\    gl_Position = vec4(p.x * u_inv_size.x * 2.0 - 1.0, 1.0 - p.y * u_inv_size.y * 2.0, 0.0, 1.0);
    \\    v_uv = vec2(a_uv) + corner * vec2(a_size);
    \\    v_local = vec2(p.x, corner.y * float(a_size.y));
    \\    v_kind = a_kind;
    \\    v_size = vec2(a_size);
    \\    v_color = a_color;
    \\}
;

const frag_src: [*:0]const u8 =
    \\#version 330 core
    \\uniform sampler2D u_atlas;
    \\uniform float u_gamma;
    \\uniform float u_contrast;
    \\in vec2 v_uv;
    \\in vec2 v_local;
    \\flat in uvec2 v_kind;
    \\flat in vec2 v_size;
    \\flat in vec4 v_color;
    \\layout(location = 0, index = 0) out vec4 out_color;
    \\layout(location = 0, index = 1) out vec4 out_cover;
    \\void main() {
    \\    out_color = vec4(v_color.rgb, 1.0);
    \\    float a = v_color.a;
    \\    if (v_kind.x == 1u) {
    \\        ivec2 tc = clamp(ivec2(v_uv), ivec2(0), ivec2(2047));
    \\        vec3 cov = texelFetch(u_atlas, tc, 0).rgb;
    \\        if (u_contrast != 1.0) {
    \\            cov = pow(max(cov, vec3(0.0)), vec3(1.0 / max(0.1, u_contrast)));
    \\        }
    \\        if (u_gamma > 0.5) {
    \\            float lum = dot(v_color.rgb, vec3(0.299, 0.587, 0.114));
    \\            cov = pow(max(cov, vec3(0.0)), vec3(mix(0.65, 1.0, lum * 0.5)));
    \\        }
    \\        vec3 t = cov * a;
    \\        out_cover = vec4(t, max(t.r, max(t.g, t.b)));
    \\        return;
    \\    }
    \\    if (v_kind.x == 4u) {
    \\        ivec2 tc = clamp(ivec2(v_uv), ivec2(0), ivec2(2047));
    \\        vec4 px = texelFetch(u_atlas, tc, 0);
    \\        out_color = vec4(px.rgb, 1.0);
    \\        out_cover = vec4(px.a * a);
    \\        return;
    \\    }
    \\    float period = max(1.0, float(v_kind.y));
    \\    if (v_kind.x == 2u) {
    \\        float mid = v_size.y * 0.5;
    \\        float thick = max(1.0, v_size.y * 0.2);
    \\        float y = mid + (mid - thick) * sin(v_local.x * 6.2831853 / period);
    \\        a *= clamp(thick * 0.5 + 0.5 - abs(v_local.y - y), 0.0, 1.0);
    \\    } else if (v_kind.x == 3u) {
    \\        a *= fract(v_local.x / period) < 0.5 ? 1.0 : 0.0;
    \\    }
    \\    out_cover = vec4(a);
    \\}
;

const img_vert_src: [*:0]const u8 =
    \\#version 330 core
    \\uniform vec2 u_inv_size;
    \\layout(location = 0) in vec2 a_pos;
    \\layout(location = 1) in vec2 a_uv;
    \\out vec2 v_uv;
    \\void main() {
    \\    gl_Position = vec4(a_pos.x * u_inv_size.x * 2.0 - 1.0, 1.0 - a_pos.y * u_inv_size.y * 2.0, 0.0, 1.0);
    \\    v_uv = a_uv;
    \\}
;

const img_frag_src: [*:0]const u8 =
    \\#version 330 core
    \\uniform sampler2D u_tex;
    \\in vec2 v_uv;
    \\out vec4 out_color;
    \\void main() {
    \\    out_color = texture(u_tex, v_uv);
    \\}
;

const PFN_wglCreateContextAttribsARB = *const fn (c.HDC, c.HGLRC, ?[*]const c_int) callconv(.winapi) c.HGLRC;
const PFN_wglSwapIntervalEXT = *const fn (c_int) callconv(.winapi) c.WINBOOL;

const GlProcs = struct {
    createShader: *const fn (c.GLenum) callconv(.winapi) c.GLuint,
    deleteShader: *const fn (c.GLuint) callconv(.winapi) void,
    shaderSource: *const fn (c.GLuint, c.GLsizei, [*]const [*:0]const u8, ?[*]const c.GLint) callconv(.winapi) void,
    compileShader: *const fn (c.GLuint) callconv(.winapi) void,
    getShaderiv: *const fn (c.GLuint, c.GLenum, *c.GLint) callconv(.winapi) void,
    getShaderInfoLog: *const fn (c.GLuint, c.GLsizei, ?*c.GLsizei, [*]u8) callconv(.winapi) void,
    createProgram: *const fn () callconv(.winapi) c.GLuint,
    deleteProgram: *const fn (c.GLuint) callconv(.winapi) void,
    attachShader: *const fn (c.GLuint, c.GLuint) callconv(.winapi) void,
    linkProgram: *const fn (c.GLuint) callconv(.winapi) void,
    getProgramiv: *const fn (c.GLuint, c.GLenum, *c.GLint) callconv(.winapi) void,
    getProgramInfoLog: *const fn (c.GLuint, c.GLsizei, ?*c.GLsizei, [*]u8) callconv(.winapi) void,
    useProgram: *const fn (c.GLuint) callconv(.winapi) void,
    getUniformLocation: *const fn (c.GLuint, [*:0]const u8) callconv(.winapi) c.GLint,
    uniform1i: *const fn (c.GLint, c.GLint) callconv(.winapi) void,
    uniform1f: *const fn (c.GLint, f32) callconv(.winapi) void,
    uniform2f: *const fn (c.GLint, f32, f32) callconv(.winapi) void,
    genVertexArrays: *const fn (c.GLsizei, [*]c.GLuint) callconv(.winapi) void,
    deleteVertexArrays: *const fn (c.GLsizei, [*]const c.GLuint) callconv(.winapi) void,
    bindVertexArray: *const fn (c.GLuint) callconv(.winapi) void,
    genBuffers: *const fn (c.GLsizei, [*]c.GLuint) callconv(.winapi) void,
    deleteBuffers: *const fn (c.GLsizei, [*]const c.GLuint) callconv(.winapi) void,
    bindBuffer: *const fn (c.GLenum, c.GLuint) callconv(.winapi) void,
    bufferData: *const fn (c.GLenum, isize, ?*const anyopaque, c.GLenum) callconv(.winapi) void,
    bufferSubData: *const fn (c.GLenum, isize, isize, *const anyopaque) callconv(.winapi) void,
    enableVertexAttribArray: *const fn (c.GLuint) callconv(.winapi) void,
    vertexAttribPointer: *const fn (c.GLuint, c.GLint, c.GLenum, c.GLboolean, c.GLsizei, ?*const anyopaque) callconv(.winapi) void,
    vertexAttribIPointer: *const fn (c.GLuint, c.GLint, c.GLenum, c.GLsizei, ?*const anyopaque) callconv(.winapi) void,
    vertexAttribDivisor: *const fn (c.GLuint, c.GLuint) callconv(.winapi) void,
    drawArraysInstanced: *const fn (c.GLenum, c.GLint, c.GLsizei, c.GLsizei) callconv(.winapi) void,
    activeTexture: *const fn (c.GLenum) callconv(.winapi) void,
    blendFuncSeparate: *const fn (c.GLenum, c.GLenum, c.GLenum, c.GLenum) callconv(.winapi) void,

    fn getProc(gl_dll: c.HMODULE, comptime T: type, name: [*:0]const u8) !T {
        const p = c.wglGetProcAddress(name);
        const pv = @intFromPtr(p);
        if (pv != 0 and pv != 1 and pv != 2 and pv != 3 and pv != std.math.maxInt(usize)) {
            return @ptrCast(p);
        }
        const f = c.GetProcAddress(gl_dll, name) orelse return error.OpenGlProcMissing;
        return @ptrCast(f);
    }

    fn load(gl_dll: c.HMODULE) !GlProcs {
        return .{
            .createShader = try getProc(gl_dll, @FieldType(GlProcs, "createShader"), "glCreateShader"),
            .deleteShader = try getProc(gl_dll, @FieldType(GlProcs, "deleteShader"), "glDeleteShader"),
            .shaderSource = try getProc(gl_dll, @FieldType(GlProcs, "shaderSource"), "glShaderSource"),
            .compileShader = try getProc(gl_dll, @FieldType(GlProcs, "compileShader"), "glCompileShader"),
            .getShaderiv = try getProc(gl_dll, @FieldType(GlProcs, "getShaderiv"), "glGetShaderiv"),
            .getShaderInfoLog = try getProc(gl_dll, @FieldType(GlProcs, "getShaderInfoLog"), "glGetShaderInfoLog"),
            .createProgram = try getProc(gl_dll, @FieldType(GlProcs, "createProgram"), "glCreateProgram"),
            .deleteProgram = try getProc(gl_dll, @FieldType(GlProcs, "deleteProgram"), "glDeleteProgram"),
            .attachShader = try getProc(gl_dll, @FieldType(GlProcs, "attachShader"), "glAttachShader"),
            .linkProgram = try getProc(gl_dll, @FieldType(GlProcs, "linkProgram"), "glLinkProgram"),
            .getProgramiv = try getProc(gl_dll, @FieldType(GlProcs, "getProgramiv"), "glGetProgramiv"),
            .getProgramInfoLog = try getProc(gl_dll, @FieldType(GlProcs, "getProgramInfoLog"), "glGetProgramInfoLog"),
            .useProgram = try getProc(gl_dll, @FieldType(GlProcs, "useProgram"), "glUseProgram"),
            .getUniformLocation = try getProc(gl_dll, @FieldType(GlProcs, "getUniformLocation"), "glGetUniformLocation"),
            .uniform1i = try getProc(gl_dll, @FieldType(GlProcs, "uniform1i"), "glUniform1i"),
            .uniform1f = try getProc(gl_dll, @FieldType(GlProcs, "uniform1f"), "glUniform1f"),
            .uniform2f = try getProc(gl_dll, @FieldType(GlProcs, "uniform2f"), "glUniform2f"),
            .genVertexArrays = try getProc(gl_dll, @FieldType(GlProcs, "genVertexArrays"), "glGenVertexArrays"),
            .deleteVertexArrays = try getProc(gl_dll, @FieldType(GlProcs, "deleteVertexArrays"), "glDeleteVertexArrays"),
            .bindVertexArray = try getProc(gl_dll, @FieldType(GlProcs, "bindVertexArray"), "glBindVertexArray"),
            .genBuffers = try getProc(gl_dll, @FieldType(GlProcs, "genBuffers"), "glGenBuffers"),
            .deleteBuffers = try getProc(gl_dll, @FieldType(GlProcs, "deleteBuffers"), "glDeleteBuffers"),
            .bindBuffer = try getProc(gl_dll, @FieldType(GlProcs, "bindBuffer"), "glBindBuffer"),
            .bufferData = try getProc(gl_dll, @FieldType(GlProcs, "bufferData"), "glBufferData"),
            .bufferSubData = try getProc(gl_dll, @FieldType(GlProcs, "bufferSubData"), "glBufferSubData"),
            .enableVertexAttribArray = try getProc(gl_dll, @FieldType(GlProcs, "enableVertexAttribArray"), "glEnableVertexAttribArray"),
            .vertexAttribPointer = try getProc(gl_dll, @FieldType(GlProcs, "vertexAttribPointer"), "glVertexAttribPointer"),
            .vertexAttribIPointer = try getProc(gl_dll, @FieldType(GlProcs, "vertexAttribIPointer"), "glVertexAttribIPointer"),
            .vertexAttribDivisor = try getProc(gl_dll, @FieldType(GlProcs, "vertexAttribDivisor"), "glVertexAttribDivisor"),
            .drawArraysInstanced = try getProc(gl_dll, @FieldType(GlProcs, "drawArraysInstanced"), "glDrawArraysInstanced"),
            .activeTexture = try getProc(gl_dll, @FieldType(GlProcs, "activeTexture"), "glActiveTexture"),
            .blendFuncSeparate = try getProc(gl_dll, @FieldType(GlProcs, "blendFuncSeparate"), "glBlendFuncSeparate"),
        };
    }
};

fn compileShader(gl: *const GlProcs, kind: c.GLenum, src: [*:0]const u8) !c.GLuint {
    const sh = gl.createShader(kind);
    var ptrs = [_][*:0]const u8{src};
    gl.shaderSource(sh, 1, &ptrs, null);
    gl.compileShader(sh);
    var ok: c.GLint = 0;
    gl.getShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var log_buf: [512]u8 = undefined;
        var log_len: c.GLsizei = 0;
        gl.getShaderInfoLog(sh, log_buf.len, &log_len, &log_buf);
        if (log_len > 0) std.log.err("GLSL compile error: {s}", .{log_buf[0..@intCast(log_len)]});
        gl.deleteShader(sh);
        return error.OpenGlShaderCompile;
    }
    return sh;
}

fn linkProgram(gl: *const GlProcs, vs_src: [*:0]const u8, fs_src: [*:0]const u8) !c.GLuint {
    const vs = try compileShader(gl, GL_VERTEX_SHADER, vs_src);
    defer gl.deleteShader(vs);
    const fs = try compileShader(gl, GL_FRAGMENT_SHADER, fs_src);
    defer gl.deleteShader(fs);
    const prog = gl.createProgram();
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    var linked: c.GLint = 0;
    gl.getProgramiv(prog, GL_LINK_STATUS, &linked);
    if (linked == 0) {
        var log_buf: [512]u8 = undefined;
        var log_len: c.GLsizei = 0;
        gl.getProgramInfoLog(prog, log_buf.len, &log_len, &log_buf);
        if (log_len > 0) std.log.err("GLSL link error: {s}", .{log_buf[0..@intCast(log_len)]});
        gl.deleteProgram(prog);
        return error.OpenGlProgramLink;
    }
    return prog;
}

pub const OpenGlGpu = struct {
    gpa: std.mem.Allocator,
    hwnd: c.HWND,
    hdc: c.HDC,
    rc: c.HGLRC,
    gl_dll: c.HMODULE,
    gl: GlProcs,
    width: u32,
    height: u32,
    opacity: f32 = 1.0,
    opacity_cells: bool = false,
    gamma_blending: bool = false,
    text_contrast: f32 = 1.0,

    prog: c.GLuint = 0,
    u_inv_size: c.GLint = -1,
    u_gamma: c.GLint = -1,
    u_contrast: c.GLint = -1,
    vao: c.GLuint = 0,
    vbo: c.GLuint = 0,
    vbo_cap: usize = 0,
    atlas: c.GLuint = 0,

    img_prog: c.GLuint = 0,
    img_u_inv_size: c.GLint = -1,
    img_vao: c.GLuint = 0,
    img_vbo: c.GLuint = 0,
    img_texs: std.AutoHashMapUnmanaged(u32, TexEntry) = .empty,
    frame_seq: u64 = 0,
    back_scratch: std.ArrayList(Quad) = .empty,

    pub fn init(gpa: std.mem.Allocator, hwnd: c.HWND, width: u32, height: u32) !OpenGlGpu {
        const L = std.unicode.utf8ToUtf16LeStringLiteral;
        const hdc = c.GetDC(hwnd) orelse return error.OpenGlDc;
        errdefer _ = c.ReleaseDC(hwnd, hdc);

        var pfd = std.mem.zeroes(c.PIXELFORMATDESCRIPTOR);
        pfd.nSize = @sizeOf(c.PIXELFORMATDESCRIPTOR);
        pfd.nVersion = 1;
        pfd.dwFlags = c.PFD_DRAW_TO_WINDOW | c.PFD_SUPPORT_OPENGL | c.PFD_DOUBLEBUFFER;
        pfd.iPixelType = c.PFD_TYPE_RGBA;
        pfd.cColorBits = 32;
        pfd.cAlphaBits = 8;
        pfd.iLayerType = c.PFD_MAIN_PLANE;

        const pf = c.ChoosePixelFormat(hdc, &pfd);
        if (pf == 0) return error.OpenGlPixelFormat;
        if (c.SetPixelFormat(hdc, pf, &pfd) == 0) return error.OpenGlPixelFormat;

        const legacy = c.wglCreateContext(hdc) orelse return error.OpenGlContext;
        if (c.wglMakeCurrent(hdc, legacy) == 0) {
            _ = c.wglDeleteContext(legacy);
            return error.OpenGlContext;
        }

        const create_attribs_ptr = c.wglGetProcAddress("wglCreateContextAttribsARB");
        if (create_attribs_ptr == null) {
            _ = c.wglMakeCurrent(null, null);
            _ = c.wglDeleteContext(legacy);
            return error.OpenGlCoreUnsupported;
        }
        const create_attribs: PFN_wglCreateContextAttribsARB = @ptrCast(create_attribs_ptr);
        const attribs = [_]c_int{
            WGL_CONTEXT_MAJOR_VERSION_ARB, 3,
            WGL_CONTEXT_MINOR_VERSION_ARB, 3,
            WGL_CONTEXT_PROFILE_MASK_ARB,  WGL_CONTEXT_CORE_PROFILE_BIT_ARB,
            0,
        };
        const rc = create_attribs(hdc, null, &attribs) orelse {
            _ = c.wglMakeCurrent(null, null);
            _ = c.wglDeleteContext(legacy);
            return error.OpenGlCoreUnsupported;
        };
        _ = c.wglMakeCurrent(null, null);
        _ = c.wglDeleteContext(legacy);
        errdefer _ = c.wglDeleteContext(rc);
        if (c.wglMakeCurrent(hdc, rc) == 0) return error.OpenGlContext;
        errdefer _ = c.wglMakeCurrent(null, null);

        if (c.wglGetProcAddress("wglSwapIntervalEXT")) |si_ptr| {
            const swap_interval: PFN_wglSwapIntervalEXT = @ptrCast(si_ptr);
            _ = swap_interval(1);
        }

        const gl_dll = c.LoadLibraryW(L("opengl32.dll")) orelse return error.OpenGlDllMissing;
        errdefer _ = c.FreeLibrary(gl_dll);
        const gl = try GlProcs.load(gl_dll);

        var r: OpenGlGpu = .{
            .gpa = gpa,
            .hwnd = hwnd,
            .hdc = hdc,
            .rc = rc,
            .gl_dll = gl_dll,
            .gl = gl,
            .width = @max(width, 1),
            .height = @max(height, 1),
        };
        errdefer r.destroyGlObjects();

        r.prog = try linkProgram(&r.gl, vert_src, frag_src);
        r.gl.useProgram(r.prog);
        r.u_inv_size = r.gl.getUniformLocation(r.prog, "u_inv_size");
        r.u_gamma = r.gl.getUniformLocation(r.prog, "u_gamma");
        r.u_contrast = r.gl.getUniformLocation(r.prog, "u_contrast");
        r.gl.uniform1i(r.gl.getUniformLocation(r.prog, "u_atlas"), 0);

        r.gl.genVertexArrays(1, @ptrCast(&r.vao));
        r.gl.genBuffers(1, @ptrCast(&r.vbo));
        r.gl.bindVertexArray(r.vao);
        r.gl.bindBuffer(GL_ARRAY_BUFFER, r.vbo);
        const stride: c.GLsizei = @sizeOf(Quad);
        r.gl.enableVertexAttribArray(0);
        r.gl.vertexAttribIPointer(0, 2, c.GL_SHORT, stride, @ptrFromInt(0));
        r.gl.vertexAttribDivisor(0, 1);
        r.gl.enableVertexAttribArray(1);
        r.gl.vertexAttribIPointer(1, 2, c.GL_UNSIGNED_SHORT, stride, @ptrFromInt(4));
        r.gl.vertexAttribDivisor(1, 1);
        r.gl.enableVertexAttribArray(2);
        r.gl.vertexAttribIPointer(2, 2, c.GL_UNSIGNED_SHORT, stride, @ptrFromInt(8));
        r.gl.vertexAttribDivisor(2, 1);
        r.gl.enableVertexAttribArray(3);
        r.gl.vertexAttribIPointer(3, 2, c.GL_UNSIGNED_SHORT, stride, @ptrFromInt(12));
        r.gl.vertexAttribDivisor(3, 1);
        r.gl.enableVertexAttribArray(4);
        r.gl.vertexAttribPointer(4, 4, c.GL_UNSIGNED_BYTE, c.GL_TRUE, stride, @ptrFromInt(16));
        r.gl.vertexAttribDivisor(4, 1);

        r.img_prog = try linkProgram(&r.gl, img_vert_src, img_frag_src);
        r.gl.useProgram(r.img_prog);
        r.img_u_inv_size = r.gl.getUniformLocation(r.img_prog, "u_inv_size");
        r.gl.uniform1i(r.gl.getUniformLocation(r.img_prog, "u_tex"), 0);

        r.gl.genVertexArrays(1, @ptrCast(&r.img_vao));
        r.gl.genBuffers(1, @ptrCast(&r.img_vbo));
        r.gl.bindVertexArray(r.img_vao);
        r.gl.bindBuffer(GL_ARRAY_BUFFER, r.img_vbo);
        r.gl.enableVertexAttribArray(0);
        r.gl.vertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 16, @ptrFromInt(0));
        r.gl.enableVertexAttribArray(1);
        r.gl.vertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, 16, @ptrFromInt(8));

        c.glGenTextures(1, &r.atlas);
        r.gl.activeTexture(GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, r.atlas);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, atlas_size, atlas_size, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);

        c.glDisable(c.GL_CULL_FACE);
        c.glDisable(c.GL_DEPTH_TEST);
        c.glEnable(c.GL_BLEND);
        r.gl.blendFuncSeparate(GL_SRC1_COLOR, GL_ONE_MINUS_SRC1_COLOR, c.GL_ONE, c.GL_ZERO);
        return r;
    }

    fn destroyGlObjects(r: *OpenGlGpu) void {
        var it = r.img_texs.valueIterator();
        while (it.next()) |e| {
            if (e.tex != 0) c.glDeleteTextures(1, &e.tex);
        }
        r.img_texs.deinit(r.gpa);
        r.back_scratch.deinit(r.gpa);
        if (r.img_vbo != 0) r.gl.deleteBuffers(1, @ptrCast(&r.img_vbo));
        if (r.img_vao != 0) r.gl.deleteVertexArrays(1, @ptrCast(&r.img_vao));
        if (r.img_prog != 0) r.gl.deleteProgram(r.img_prog);
        if (r.vbo != 0) r.gl.deleteBuffers(1, @ptrCast(&r.vbo));
        if (r.vao != 0) r.gl.deleteVertexArrays(1, @ptrCast(&r.vao));
        if (r.atlas != 0) c.glDeleteTextures(1, &r.atlas);
        if (r.prog != 0) r.gl.deleteProgram(r.prog);
        r.img_vbo = 0;
        r.img_vao = 0;
        r.img_prog = 0;
        r.vbo = 0;
        r.vao = 0;
        r.atlas = 0;
        r.prog = 0;
    }

    pub fn deinit(r: *OpenGlGpu) void {
        _ = c.wglMakeCurrent(r.hdc, r.rc);
        r.destroyGlObjects();
        _ = c.wglMakeCurrent(null, null);
        _ = c.wglDeleteContext(r.rc);
        _ = c.ReleaseDC(r.hwnd, r.hdc);
        _ = c.FreeLibrary(r.gl_dll);
    }

    pub fn resize(r: *OpenGlGpu, width: u32, height: u32) !void {
        r.width = @max(width, 1);
        r.height = @max(height, 1);
    }

    pub fn upload(r: *OpenGlGpu, x: u32, y: u32, w: u32, h: u32, rgba: []const u8) void {
        if (w == 0 or h == 0) return;
        const need = @as(usize, w) * @as(usize, h) * 4;
        if (rgba.len < need) return;
        if (c.wglGetCurrentContext() != r.rc) _ = c.wglMakeCurrent(r.hdc, r.rc);
        r.gl.activeTexture(GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, r.atlas);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, @intCast(x), @intCast(y), @intCast(w), @intCast(h), c.GL_RGBA, c.GL_UNSIGNED_BYTE, rgba.ptr);
    }

    fn drawQuads(r: *OpenGlGpu, list: []const Quad) !void {
        if (list.len == 0) return;
        r.gl.useProgram(r.prog);
        r.gl.uniform2f(
            r.u_inv_size,
            1.0 / @as(f32, @floatFromInt(r.width)),
            1.0 / @as(f32, @floatFromInt(r.height)),
        );
        r.gl.uniform1f(r.u_gamma, if (r.gamma_blending) 1.0 else 0.0);
        r.gl.uniform1f(r.u_contrast, r.text_contrast);
        r.gl.activeTexture(GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, r.atlas);
        r.gl.blendFuncSeparate(GL_SRC1_COLOR, GL_ONE_MINUS_SRC1_COLOR, c.GL_ONE, c.GL_ZERO);
        r.gl.bindVertexArray(r.vao);
        r.gl.bindBuffer(GL_ARRAY_BUFFER, r.vbo);
        if (list.len > r.vbo_cap) {
            r.vbo_cap = try std.math.ceilPowerOfTwo(usize, @max(list.len, 4096));
        }
        r.gl.bufferData(GL_ARRAY_BUFFER, @intCast(r.vbo_cap * @sizeOf(Quad)), null, GL_STREAM_DRAW);
        const bytes = std.mem.sliceAsBytes(list);
        r.gl.bufferSubData(GL_ARRAY_BUFFER, 0, @intCast(bytes.len), bytes.ptr);
        r.gl.drawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, 4, @intCast(list.len));
    }

    fn drawQuadsPair(r: *OpenGlGpu, back: []const Quad, front: []const Quad) !void {
        const n = back.len + front.len;
        if (n == 0) return;
        r.gl.useProgram(r.prog);
        r.gl.uniform2f(
            r.u_inv_size,
            1.0 / @as(f32, @floatFromInt(r.width)),
            1.0 / @as(f32, @floatFromInt(r.height)),
        );
        r.gl.uniform1f(r.u_gamma, if (r.gamma_blending) 1.0 else 0.0);
        r.gl.uniform1f(r.u_contrast, r.text_contrast);
        r.gl.activeTexture(GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, r.atlas);
        r.gl.blendFuncSeparate(GL_SRC1_COLOR, GL_ONE_MINUS_SRC1_COLOR, c.GL_ONE, c.GL_ZERO);
        r.gl.bindVertexArray(r.vao);
        r.gl.bindBuffer(GL_ARRAY_BUFFER, r.vbo);
        if (n > r.vbo_cap) {
            r.vbo_cap = try std.math.ceilPowerOfTwo(usize, @max(n, 4096));
        }
        r.gl.bufferData(GL_ARRAY_BUFFER, @intCast(r.vbo_cap * @sizeOf(Quad)), null, GL_STREAM_DRAW);
        const a = std.mem.sliceAsBytes(back);
        const b = std.mem.sliceAsBytes(front);
        if (a.len > 0) r.gl.bufferSubData(GL_ARRAY_BUFFER, 0, @intCast(a.len), a.ptr);
        if (b.len > 0) r.gl.bufferSubData(GL_ARRAY_BUFFER, @intCast(a.len), @intCast(b.len), b.ptr);
        r.gl.drawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, 4, @intCast(n));
    }

    fn evictStaleImages(r: *OpenGlGpu) void {
        if (r.img_texs.count() <= 64) return;
        var to_del: std.ArrayList(u32) = .empty;
        defer to_del.deinit(r.gpa);
        var it = r.img_texs.iterator();
        while (it.next()) |kv| {
            if (r.frame_seq -| kv.value_ptr.last_use > 600) {
                to_del.append(r.gpa, kv.key_ptr.*) catch break;
            }
        }
        for (to_del.items) |k| {
            if (r.img_texs.fetchRemove(k)) |rm| {
                if (rm.value.tex != 0) c.glDeleteTextures(1, &rm.value.tex);
            }
        }
    }

    fn drawImage(r: *OpenGlGpu, im: DrawImage) void {
        if (im.dst_w <= 0 or im.dst_h <= 0 or im.img_w == 0 or im.img_h == 0) return;
        const need = @as(usize, im.img_w) * @as(usize, im.img_h) * 4;
        if (im.rgba.len < need) return;

        const entry = r.img_texs.getPtr(im.id) orelse blk: {
            var tex: c.GLuint = 0;
            c.glGenTextures(1, &tex);
            r.gl.activeTexture(GL_TEXTURE0);
            c.glBindTexture(c.GL_TEXTURE_2D, tex);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, @intCast(im.img_w), @intCast(im.img_h), 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, im.rgba.ptr);
            r.img_texs.put(r.gpa, im.id, .{ .tex = tex, .gen = im.gen, .w = im.img_w, .h = im.img_h, .last_use = r.frame_seq }) catch {
                c.glDeleteTextures(1, &tex);
                return;
            };
            break :blk r.img_texs.getPtr(im.id).?;
        };
        if (entry.gen != im.gen or entry.w != im.img_w or entry.h != im.img_h) {
            r.gl.activeTexture(GL_TEXTURE0);
            c.glBindTexture(c.GL_TEXTURE_2D, entry.tex);
            c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, @intCast(im.img_w), @intCast(im.img_h), 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, im.rgba.ptr);
            entry.gen = im.gen;
            entry.w = im.img_w;
            entry.h = im.img_h;
        }
        entry.last_use = r.frame_seq;

        const sw: f32 = @floatFromInt(if (im.src_w > 0) im.src_w else im.img_w -| im.src_x);
        const sh: f32 = @floatFromInt(if (im.src_h > 0) im.src_h else im.img_h -| im.src_y);
        const tu0: f32 = @as(f32, @floatFromInt(im.src_x)) / @as(f32, @floatFromInt(im.img_w));
        const tv0: f32 = @as(f32, @floatFromInt(im.src_y)) / @as(f32, @floatFromInt(im.img_h));
        const tu1: f32 = tu0 + sw / @as(f32, @floatFromInt(im.img_w));
        const tv1: f32 = tv0 + sh / @as(f32, @floatFromInt(im.img_h));
        const x0: f32 = @floatFromInt(im.dst_x);
        const y0: f32 = @floatFromInt(im.dst_y);
        const x1: f32 = x0 + @as(f32, @floatFromInt(im.dst_w));
        const y1: f32 = y0 + @as(f32, @floatFromInt(im.dst_h));
        const data = [_]f32{
            x0, y0, tu0, tv0, x1, y0, tu1, tv0, x0, y1, tu0, tv1,
            x1, y0, tu1, tv0, x1, y1, tu1, tv1, x0, y1, tu0, tv1,
        };

        r.gl.useProgram(r.img_prog);
        r.gl.uniform2f(
            r.img_u_inv_size,
            1.0 / @as(f32, @floatFromInt(r.width)),
            1.0 / @as(f32, @floatFromInt(r.height)),
        );
        r.gl.activeTexture(GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, entry.tex);
        r.gl.blendFuncSeparate(c.GL_SRC_ALPHA, c.GL_ONE_MINUS_SRC_ALPHA, c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        r.gl.bindVertexArray(r.img_vao);
        r.gl.bindBuffer(GL_ARRAY_BUFFER, r.img_vbo);
        r.gl.bufferData(GL_ARRAY_BUFFER, @sizeOf(@TypeOf(data)), &data, GL_STREAM_DRAW);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
    }

    pub fn present(r: *OpenGlGpu, bg: Rgb, back: []const Quad, front: []const Quad) !void {
        return r.presentWithImages(bg, back, front, &.{}, &.{});
    }

    pub fn presentWithImages(r: *OpenGlGpu, bg: Rgb, back: []const Quad, front: []const Quad, overlay: []const Quad, images: []const DrawImage) !void {
        if (c.wglGetCurrentContext() != r.rc) _ = c.wglMakeCurrent(r.hdc, r.rc);
        r.frame_seq +%= 1;
        c.glViewport(0, 0, @intCast(r.width), @intCast(r.height));
        c.glClearColor(
            @as(f32, @floatFromInt(bg.r)) / 255.0,
            @as(f32, @floatFromInt(bg.g)) / 255.0,
            @as(f32, @floatFromInt(bg.b)) / 255.0,
            r.opacity,
        );
        c.glClear(c.GL_COLOR_BUFFER_BIT);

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

        if (images.len == 0) {
            try r.drawQuadsPair(eff_back, front);
            if (overlay.len > 0) try r.drawQuads(overlay);
        } else {
            try r.drawQuads(eff_back);
            for (images) |im| if (im.z_index < 0) r.drawImage(im);
            try r.drawQuads(front);
            for (images) |im| if (im.z_index >= 0) r.drawImage(im);
            if (overlay.len > 0) try r.drawQuads(overlay);
            r.evictStaleImages();
        }
        _ = c.SwapBuffers(r.hdc);
    }
};
