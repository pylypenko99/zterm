//! OpenGL 3.3 Core (WGL) renderer backend for Windows: one instanced draw call
//! per frame with dual-source ClearType blending.
const std = @import("std");
const c = @import("c");
const render = @import("render");
const Quad = render.Quad;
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
    \\        vec3 t = texelFetch(u_atlas, tc, 0).rgb * a;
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
    prog: c.GLuint = 0,
    u_inv_size: c.GLint = -1,
    vao: c.GLuint = 0,
    vbo: c.GLuint = 0,
    vbo_cap: usize = 0,
    atlas: c.GLuint = 0,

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

        const vs = try compileShader(&r.gl, GL_VERTEX_SHADER, vert_src);
        defer r.gl.deleteShader(vs);
        const fs = try compileShader(&r.gl, GL_FRAGMENT_SHADER, frag_src);
        defer r.gl.deleteShader(fs);
        r.prog = r.gl.createProgram();
        r.gl.attachShader(r.prog, vs);
        r.gl.attachShader(r.prog, fs);
        r.gl.linkProgram(r.prog);
        var linked: c.GLint = 0;
        r.gl.getProgramiv(r.prog, GL_LINK_STATUS, &linked);
        if (linked == 0) {
            var log_buf: [512]u8 = undefined;
            var log_len: c.GLsizei = 0;
            r.gl.getProgramInfoLog(r.prog, log_buf.len, &log_len, &log_buf);
            if (log_len > 0) std.log.err("GLSL link error: {s}", .{log_buf[0..@intCast(log_len)]});
            return error.OpenGlProgramLink;
        }
        r.gl.useProgram(r.prog);
        r.u_inv_size = r.gl.getUniformLocation(r.prog, "u_inv_size");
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
        if (r.vbo != 0) r.gl.deleteBuffers(1, @ptrCast(&r.vbo));
        if (r.vao != 0) r.gl.deleteVertexArrays(1, @ptrCast(&r.vao));
        if (r.atlas != 0) c.glDeleteTextures(1, &r.atlas);
        if (r.prog != 0) r.gl.deleteProgram(r.prog);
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
        r.gl.activeTexture(GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, r.atlas);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, @intCast(x), @intCast(y), @intCast(w), @intCast(h), c.GL_RGBA, c.GL_UNSIGNED_BYTE, rgba.ptr);
    }

    pub fn present(r: *OpenGlGpu, bg: Rgb, back: []const Quad, front: []const Quad) !void {
        c.glViewport(0, 0, @intCast(r.width), @intCast(r.height));
        c.glClearColor(
            @as(f32, @floatFromInt(bg.r)) / 255.0,
            @as(f32, @floatFromInt(bg.g)) / 255.0,
            @as(f32, @floatFromInt(bg.b)) / 255.0,
            r.opacity,
        );
        c.glClear(c.GL_COLOR_BUFFER_BIT);

        const n = back.len + front.len;
        if (n > 0) {
            r.gl.useProgram(r.prog);
            r.gl.uniform2f(
                r.u_inv_size,
                1.0 / @as(f32, @floatFromInt(r.width)),
                1.0 / @as(f32, @floatFromInt(r.height)),
            );
            r.gl.activeTexture(GL_TEXTURE0);
            c.glBindTexture(c.GL_TEXTURE_2D, r.atlas);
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
        _ = c.SwapBuffers(r.hdc);
    }
};
