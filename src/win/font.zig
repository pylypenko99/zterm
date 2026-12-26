//! DirectWrite font loading, system fallback, color emoji (COLR), ligatures,
//! and ClearType glyph rasterisation.
const std = @import("std");
const c = @import("c");
const com = @import("com.zig");
const render = @import("render");

const Style = render.FontStyle;
const Bitmap = render.Bitmap;

const ColorLayer = struct {
    x: i32,
    y: i32,
    w: u32,
    h: u32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
    mask: []u8,
};

pub const Antialias = enum { lcd, grayscale, none };
pub const Hinting = enum { none, slight, medium, full };
pub const Options = struct {
    antialias: Antialias = .lcd,
    hinting: Hinting = .full,
    thickness: f32 = 0.0,
};

pub const Font = struct {
    gpa: std.mem.Allocator,
    factory: [*c]c.IDWriteFactory2,
    analyzer: [*c]c.IDWriteTextAnalyzer = null,
    fallback: [*c]c.IDWriteFontFallback = null,
    collection: [*c]c.IDWriteFontCollection = null,
    faces: [4][*c]c.IDWriteFontFace = @splat(null),
    family: [:0]const u16,
    em: f32,
    cell_w: u32 = 0,
    cell_h: u32 = 0,
    baseline: i32 = 0,
    underline_y: i32 = 0,
    line_h: u32 = 1,
    strike_y: i32 = 0,
    ligatures: bool = true,
    color_emoji: bool = true,
    opts: Options = .{},
    scratch: std.ArrayList(u8) = .empty,
    color_scratch: std.ArrayList(u8) = .empty,
    layer_scratch: std.ArrayList(u8) = .empty,

    /// `px` is the em size in physical pixels.
    pub fn init(gpa: std.mem.Allocator, name: []const u8, px: f32) !Font {
        return initWithOptions(gpa, name, null, null, null, px, 0, 0, .{});
    }

    pub fn initEx(
        gpa: std.mem.Allocator,
        name: []const u8,
        bold: ?[]const u8,
        italic: ?[]const u8,
        bold_italic: ?[]const u8,
        px: f32,
        offset_x: i32,
        offset_y: i32,
    ) !Font {
        return initWithOptions(gpa, name, bold, italic, bold_italic, px, offset_x, offset_y, .{});
    }

    pub fn initWithOptions(
        gpa: std.mem.Allocator,
        name: []const u8,
        bold: ?[]const u8,
        italic: ?[]const u8,
        bold_italic: ?[]const u8,
        px: f32,
        offset_x: i32,
        offset_y: i32,
        opts: Options,
    ) !Font {
        const family = try std.unicode.utf8ToUtf16LeAllocZ(gpa, name);
        errdefer gpa.free(family);
        var raw: [*c]c.IUnknown = null;
        try com.check(c.DWriteCreateFactory(c.DWRITE_FACTORY_TYPE_SHARED, &com.IID_IDWriteFactory2, &raw));
        var f: Font = .{
            .gpa = gpa,
            .factory = @ptrCast(@alignCast(raw)),
            .family = family,
            .em = px,
            .opts = .{
                .antialias = opts.antialias,
                .hinting = opts.hinting,
                .thickness = std.math.clamp(opts.thickness, -1.0, 2.0),
            },
        };
        errdefer f.deinit();
        const v = f.factory.*.lpVtbl;
        try com.check(v.*.GetSystemFontFallback.?(f.factory, &f.fallback));
        try com.check(v.*.GetSystemFontCollection.?(f.factory, &f.collection, 0));
        _ = v.*.CreateTextAnalyzer.?(f.factory, &f.analyzer);
        const overrides = [4]?[]const u8{ null, bold, italic, bold_italic };
        for (&f.faces, 0..) |*face, i| face.* = try f.loadFace(@enumFromInt(i), overrides[i]);
        f.measure(offset_x, offset_y);
        return f;
    }

    pub fn deinit(f: *Font) void {
        for (f.faces) |x| com.release(x);
        com.release(f.analyzer);
        com.release(f.collection);
        com.release(f.fallback);
        com.release(f.factory);
        f.scratch.deinit(f.gpa);
        f.color_scratch.deinit(f.gpa);
        f.layer_scratch.deinit(f.gpa);
        f.gpa.free(f.family);
    }

    pub fn ligaturesEnabled(f: *const Font) bool {
        return f.ligatures;
    }

    fn weight(s: Style) c.DWRITE_FONT_WEIGHT {
        return if (s == .bold or s == .bold_italic) c.DWRITE_FONT_WEIGHT_BOLD else c.DWRITE_FONT_WEIGHT_NORMAL;
    }
    fn slant(s: Style) c.DWRITE_FONT_STYLE {
        return if (s == .italic or s == .bold_italic) c.DWRITE_FONT_STYLE_ITALIC else c.DWRITE_FONT_STYLE_NORMAL;
    }

    fn loadFace(f: *Font, s: Style, override_utf8: ?[]const u8) ![*c]c.IDWriteFontFace {
        var index: c.UINT32 = 0;
        var exists: c.WINBOOL = 0;
        const v = f.collection.*.lpVtbl;
        const ov_w: ?[:0]u16 = if (override_utf8) |o|
            (if (o.len > 0) std.unicode.utf8ToUtf16LeAllocZ(f.gpa, o) catch null else null)
        else
            null;
        defer if (ov_w) |ow| f.gpa.free(ow);
        const names = [_]?[*:0]const u16{
            if (ov_w) |ow| ow.ptr else null,
            f.family.ptr,
            std.unicode.utf8ToUtf16LeStringLiteral("Consolas"),
            std.unicode.utf8ToUtf16LeStringLiteral("Courier New"),
        };
        for (names) |maybe_name| {
            const name = maybe_name orelse continue;
            try com.check(v.*.FindFamilyName.?(f.collection, name, &index, &exists));
            if (exists != 0) break;
        }
        if (exists == 0) return error.FontNotFound;
        var family: [*c]c.IDWriteFontFamily = null;
        try com.check(v.*.GetFontFamily.?(f.collection, index, &family));
        defer com.release(family);
        var font: [*c]c.IDWriteFont = null;
        try com.check(family.*.lpVtbl.*.GetFirstMatchingFont.?(family, weight(s), c.DWRITE_FONT_STRETCH_NORMAL, slant(s), &font));
        defer com.release(font);
        var face: [*c]c.IDWriteFontFace = null;
        try com.check(font.*.lpVtbl.*.CreateFontFace.?(font, &face));
        return face;
    }

    fn measure(f: *Font, offset_x: i32, offset_y: i32) void {
        const face = f.faces[0];
        var m: c.DWRITE_FONT_METRICS = undefined;
        face.*.lpVtbl.*.GetMetrics.?(face, &m);
        const scale = f.em / @as(f32, @floatFromInt(m.designUnitsPerEm));
        const asc = @as(f32, @floatFromInt(m.ascent)) * scale;
        const desc = @as(f32, @floatFromInt(m.descent)) * scale;
        const gap = @as(f32, @floatFromInt(m.lineGap)) * scale;
        const adv = f.advance(face, 'M', f.em);
        const base_cw: i32 = @max(1, @as(i32, @round(adv)));
        const base_ch: i32 = @max(1, @as(i32, @ceil(asc + desc + gap)));
        f.cell_w = @intCast(@max(1, base_cw + offset_x));
        f.cell_h = @intCast(@max(1, base_ch + offset_y));
        f.baseline = @max(1, @as(i32, @round(asc + gap / 2)) + @divTrunc(offset_y, 2));
        f.line_h = @max(1, @as(u32, @round(@as(f32, @floatFromInt(m.underlineThickness)) * scale)));
        f.underline_y = f.baseline - @as(i32, @round(@as(f32, @floatFromInt(m.underlinePosition)) * scale));
        f.underline_y = @min(f.underline_y, @as(i32, @intCast(f.cell_h)) - @as(i32, @intCast(f.line_h)));
        f.strike_y = f.baseline - @as(i32, @round(@as(f32, @floatFromInt(m.strikethroughPosition)) * scale));
    }

    // The W suffix comes from a wingdi.h macro that also renames this COM method.
    fn glyphIndex(face: [*c]c.IDWriteFontFace, cp: u32) u16 {
        var g: u16 = 0;
        var ch: c.UINT32 = cp;
        _ = face.*.lpVtbl.*.GetGlyphIndicesW.?(face, &ch, 1, &g);
        return g;
    }

    fn advance(_: *Font, face: [*c]c.IDWriteFontFace, cp: u32, em: f32) f32 {
        var g = glyphIndex(face, cp);
        var gm: c.DWRITE_GLYPH_METRICS = undefined;
        if (face.*.lpVtbl.*.GetDesignGlyphMetrics.?(face, &g, 1, &gm, 0) < 0) return em / 2;
        var m: c.DWRITE_FONT_METRICS = undefined;
        face.*.lpVtbl.*.GetMetrics.?(face, &m);
        return @as(f32, @floatFromInt(gm.advanceWidth)) * em / @as(f32, @floatFromInt(m.designUnitsPerEm));
    }

    fn rasterizeColorGlyph(f: *Font, run: *const c.DWRITE_GLYPH_RUN) ?Bitmap {
        var enumerator: [*c]c.IDWriteColorGlyphRunEnumerator = null;
        const hr = f.factory.*.lpVtbl.*.TranslateColorGlyphRun.?(
            f.factory,
            0,
            0,
            run,
            null,
            c.DWRITE_MEASURING_MODE_NATURAL,
            null,
            0,
            &enumerator,
        );
        if (hr < 0 or enumerator == null) return null;
        defer com.release(enumerator);

        var arena_state = std.heap.ArenaAllocator.init(f.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var layers: std.ArrayList(ColorLayer) = .empty;
        var min_x: i32 = std.math.maxInt(i32);
        var min_y: i32 = std.math.maxInt(i32);
        var max_x: i32 = std.math.minInt(i32);
        var max_y: i32 = std.math.minInt(i32);

        while (true) {
            var has_run: c.WINBOOL = 0;
            if (enumerator.*.lpVtbl.*.MoveNext.?(enumerator, &has_run) < 0 or has_run == 0) break;
            var crun: [*c]const c.DWRITE_COLOR_GLYPH_RUN = null;
            if (enumerator.*.lpVtbl.*.GetCurrentRun.?(enumerator, &crun) < 0 or crun == null) break;

            var analysis: [*c]c.IDWriteGlyphRunAnalysis = null;
            if (f.factory.*.lpVtbl.*.CreateGlyphRunAnalysis.?(
                f.factory,
                &crun.*.glyphRun,
                1,
                null,
                c.DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC,
                c.DWRITE_MEASURING_MODE_NATURAL,
                crun.*.baselineOriginX,
                crun.*.baselineOriginY,
                &analysis,
            ) < 0 or analysis == null) continue;
            defer com.release(analysis);

            var b: c.RECT = undefined;
            if (analysis.*.lpVtbl.*.GetAlphaTextureBounds.?(analysis, c.DWRITE_TEXTURE_CLEARTYPE_3x1, &b) < 0) continue;
            if (b.right <= b.left or b.bottom <= b.top) continue;
            const lw: u32 = @intCast(b.right - b.left);
            const lh: u32 = @intCast(b.bottom - b.top);
            f.layer_scratch.resize(f.gpa, lw * lh * 3) catch return null;
            if (analysis.*.lpVtbl.*.CreateAlphaTexture.?(
                analysis,
                c.DWRITE_TEXTURE_CLEARTYPE_3x1,
                &b,
                f.layer_scratch.items.ptr,
                @intCast(f.layer_scratch.items.len),
            ) < 0) continue;

            const mask = arena.alloc(u8, lw * lh) catch return null;
            for (0..lw * lh) |i| {
                const s: u16 = @as(u16, f.layer_scratch.items[i * 3]) +
                    @as(u16, f.layer_scratch.items[i * 3 + 1]) +
                    @as(u16, f.layer_scratch.items[i * 3 + 2]);
                mask[i] = @intCast(s / 3);
            }

            const is_fg = crun.*.paletteIndex == 0xFFFF;
            const rc: f32 = if (is_fg) 1.0 else std.math.clamp(crun.*.runColor.unnamed_0.r, 0.0, 1.0);
            const gc: f32 = if (is_fg) 1.0 else std.math.clamp(crun.*.runColor.unnamed_1.g, 0.0, 1.0);
            const bc: f32 = if (is_fg) 1.0 else std.math.clamp(crun.*.runColor.unnamed_2.b, 0.0, 1.0);
            const ac: f32 = if (is_fg) 1.0 else std.math.clamp(crun.*.runColor.unnamed_3.a, 0.0, 1.0);

            layers.append(arena, .{
                .x = b.left,
                .y = b.top,
                .w = lw,
                .h = lh,
                .r = rc,
                .g = gc,
                .b = bc,
                .a = ac,
                .mask = mask,
            }) catch return null;

            min_x = @min(min_x, b.left);
            min_y = @min(min_y, b.top);
            max_x = @max(max_x, b.right);
            max_y = @max(max_y, b.bottom);
        }

        if (layers.items.len == 0 or max_x <= min_x or max_y <= min_y) return null;
        const w: u32 = @intCast(max_x - min_x);
        const h: u32 = @intCast(max_y - min_y);
        const pixels = @as(usize, w) * @as(usize, h);
        const acc = arena.alloc([4]f32, pixels) catch return null;
        @memset(acc, .{ 0, 0, 0, 0 });

        for (layers.items) |ly| {
            const ox: usize = @intCast(ly.x - min_x);
            const oy: usize = @intCast(ly.y - min_y);
            for (0..ly.h) |row| {
                const dy = oy + row;
                for (0..ly.w) |col| {
                    const dx = ox + col;
                    const ma = @as(f32, @floatFromInt(ly.mask[row * ly.w + col])) / 255.0;
                    const sa = ma * ly.a;
                    if (sa <= 0.0) continue;
                    const dst = &acc[dy * w + dx];
                    const inv = 1.0 - sa;
                    // Premultiplied source-over compositing.
                    dst[0] = ly.r * sa + dst[0] * inv;
                    dst[1] = ly.g * sa + dst[1] * inv;
                    dst[2] = ly.b * sa + dst[2] * inv;
                    dst[3] = sa + dst[3] * inv;
                }
            }
        }

        f.color_scratch.resize(f.gpa, pixels * 4) catch return null;
        for (0..pixels) |i| {
            const p = acc[i];
            const out_a = std.math.clamp(p[3], 0.0, 1.0);
            if (out_a > 0.0) {
                const inv_a = 1.0 / out_a;
                f.color_scratch.items[i * 4 + 0] = @intFromFloat(@round(std.math.clamp(p[0] * inv_a, 0.0, 1.0) * 255.0));
                f.color_scratch.items[i * 4 + 1] = @intFromFloat(@round(std.math.clamp(p[1] * inv_a, 0.0, 1.0) * 255.0));
                f.color_scratch.items[i * 4 + 2] = @intFromFloat(@round(std.math.clamp(p[2] * inv_a, 0.0, 1.0) * 255.0));
                f.color_scratch.items[i * 4 + 3] = @intFromFloat(@round(out_a * 255.0));
            } else {
                @memset(f.color_scratch.items[i * 4 ..][0..4], 0);
            }
        }
        return .{ .x = min_x, .y = min_y, .w = w, .h = h, .color = true, .data = f.color_scratch.items };
    }

    fn renderModes(f: *const Font, em: f32) struct { rendering: c.DWRITE_RENDERING_MODE, measuring: c.DWRITE_MEASURING_MODE, tex: c.DWRITE_TEXTURE_TYPE } {
        if (f.opts.antialias == .none) {
            return .{
                .rendering = c.DWRITE_RENDERING_MODE_ALIASED,
                .measuring = c.DWRITE_MEASURING_MODE_GDI_CLASSIC,
                .tex = c.DWRITE_TEXTURE_ALIASED_1x1,
            };
        }
        return switch (f.opts.hinting) {
            .none => .{
                .rendering = c.DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC,
                .measuring = c.DWRITE_MEASURING_MODE_NATURAL,
                .tex = c.DWRITE_TEXTURE_CLEARTYPE_3x1,
            },
            .slight, .medium => .{
                .rendering = c.DWRITE_RENDERING_MODE_NATURAL,
                .measuring = c.DWRITE_MEASURING_MODE_GDI_NATURAL,
                .tex = c.DWRITE_TEXTURE_CLEARTYPE_3x1,
            },
            .full => .{
                .rendering = if (em > 32.0) c.DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC else c.DWRITE_RENDERING_MODE_GDI_CLASSIC,
                .measuring = c.DWRITE_MEASURING_MODE_GDI_CLASSIC,
                .tex = c.DWRITE_TEXTURE_CLEARTYPE_3x1,
            },
        };
    }

    fn postProcessMask(f: *Font, w: u32, h: u32, grayscale: bool) void {
        const px_count = @as(usize, w) * @as(usize, h);
        const data = f.scratch.items;
        if (grayscale) {
            for (0..px_count) |i| {
                const avg: u8 = @intCast((@as(u16, data[i * 3]) + @as(u16, data[i * 3 + 1]) + @as(u16, data[i * 3 + 2])) / 3);
                data[i * 3] = avg;
                data[i * 3 + 1] = avg;
                data[i * 3 + 2] = avg;
            }
        }
        if (f.opts.thickness != 0.0) {
            const exp = std.math.pow(f32, 2.0, -f.opts.thickness * 0.5);
            for (0..px_count * 3) |i| {
                const v = data[i];
                if (v == 0 or v == 255) continue;
                const norm = @as(f32, @floatFromInt(v)) / 255.0;
                const adj = std.math.clamp(std.math.pow(f32, norm, exp), 0.0, 1.0);
                data[i] = @intFromFloat(@round(adj * 255.0));
            }
            if (f.opts.thickness >= 0.6 and w > 1) {
                var row: usize = 0;
                while (row < h) : (row += 1) {
                    const base = row * @as(usize, w) * 3;
                    var col: usize = @as(usize, w) - 1;
                    while (col > 0) : (col -= 1) {
                        const dst = base + col * 3;
                        const src = base + (col - 1) * 3;
                        data[dst] = @max(data[dst], data[src] / 2);
                        data[dst + 1] = @max(data[dst + 1], data[src + 1] / 2);
                        data[dst + 2] = @max(data[dst + 2], data[src + 2] / 2);
                    }
                }
            }
        }
    }

    fn rasterizeGlyphRun(f: *Font, run: *const c.DWRITE_GLYPH_RUN, allow_color: bool) !?Bitmap {
        if (allow_color and f.color_emoji) {
            if (f.rasterizeColorGlyph(run)) |cbm| return cbm;
        }
        const modes = f.renderModes(run.fontEmSize);
        var a: [*c]c.IDWriteGlyphRunAnalysis = null;
        try com.check(f.factory.*.lpVtbl.*.CreateGlyphRunAnalysis.?(
            f.factory,
            run,
            1,
            null,
            modes.rendering,
            modes.measuring,
            0,
            0,
            &a,
        ));
        defer com.release(a);
        var b: c.RECT = undefined;
        try com.check(a.*.lpVtbl.*.GetAlphaTextureBounds.?(a, modes.tex, &b));
        if (b.right <= b.left or b.bottom <= b.top) return null;
        const w: u32 = @intCast(b.right - b.left);
        const h: u32 = @intCast(b.bottom - b.top);
        const px_count = @as(usize, w) * @as(usize, h);
        if (modes.tex == c.DWRITE_TEXTURE_ALIASED_1x1) {
            try f.layer_scratch.resize(f.gpa, px_count);
            try com.check(a.*.lpVtbl.*.CreateAlphaTexture.?(a, modes.tex, &b, f.layer_scratch.items.ptr, @intCast(px_count)));
            try f.scratch.resize(f.gpa, px_count * 3);
            for (0..px_count) |i| {
                const v = f.layer_scratch.items[i];
                f.scratch.items[i * 3] = v;
                f.scratch.items[i * 3 + 1] = v;
                f.scratch.items[i * 3 + 2] = v;
            }
        } else {
            try f.scratch.resize(f.gpa, px_count * 3);
            try com.check(a.*.lpVtbl.*.CreateAlphaTexture.?(a, modes.tex, &b, f.scratch.items.ptr, @intCast(px_count * 3)));
            f.postProcessMask(w, h, f.opts.antialias == .grayscale);
        }
        return .{ .x = b.left, .y = b.top, .w = w, .h = h, .color = false, .data = f.scratch.items };
    }

    fn rasterizeRun(f: *Font, face: [*c]c.IDWriteFontFace, em: f32, g: u16, allow_color: bool) !?Bitmap {
        var gid = g;
        var run = std.mem.zeroes(c.DWRITE_GLYPH_RUN);
        run.fontFace = face;
        run.fontEmSize = em;
        run.glyphCount = 1;
        run.glyphIndices = &gid;
        return f.rasterizeGlyphRun(&run, allow_color);
    }

    fn isEmojiCluster(cps: []const u21) bool {
        if (cps.len < 2) return false;
        for (cps) |cp| {
            if (cp == 0x200D or cp == 0xFE0F or cp == 0x20E3) return true;
            if (cp >= 0x1F1E6 and cp <= 0x1F1FF) return true; // regional indicators
            if (cp >= 0x1F3FB and cp <= 0x1F3FF) return true; // skin tone modifiers
        }
        return false;
    }

    fn encodeUtf16(cps: []const u21, dst: []u16) ?usize {
        var n: usize = 0;
        for (cps) |cp| {
            if (cp < 0x10000) {
                if (n + 1 > dst.len) return null;
                dst[n] = @intCast(cp);
                n += 1;
            } else {
                if (n + 2 > dst.len) return null;
                const v = @as(u32, cp) - 0x10000;
                dst[n] = @intCast(0xD800 + (v >> 10));
                dst[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
                n += 2;
            }
        }
        return n;
    }

    /// Rasterizes a multi-codepoint emoji grapheme cluster (ZWJ, flag, skin tone, VS16).
    /// Returns null for ordinary combining accents so the fallback loop handles them.
    pub fn rasterizeCluster(f: *Font, cps: []const u21, style: Style, cells: u32) !?Bitmap {
        if (!f.color_emoji or !isEmojiCluster(cps) or f.analyzer == null or f.fallback == null) return null;
        var utf16: [32]u16 = undefined;
        const u16_len = encodeUtf16(cps, &utf16) orelse return null;
        if (u16_len == 0) return null;

        var src: RunSource = .{ .text = &utf16, .len = @intCast(u16_len) };
        var mapped: c.UINT32 = 0;
        var dw_font: [*c]c.IDWriteFont = null;
        var map_scale: f32 = 1.0;
        if (f.fallback.*.lpVtbl.*.MapCharacters.?(
            f.fallback,
            &src.base,
            0,
            @intCast(u16_len),
            f.collection,
            f.family.ptr,
            weight(style),
            slant(style),
            c.DWRITE_FONT_STRETCH_NORMAL,
            &mapped,
            &dw_font,
            &map_scale,
        ) < 0 or dw_font == null) return null;
        defer com.release(dw_font);

        var face: [*c]c.IDWriteFontFace = null;
        if (dw_font.*.lpVtbl.*.CreateFontFace.?(dw_font, &face) < 0 or face == null) return null;
        defer com.release(face);

        var sink: ScriptSink = .{};
        if (f.analyzer.*.lpVtbl.*.AnalyzeScript.?(f.analyzer, &src.base, 0, @intCast(u16_len), &sink.base) < 0) return null;

        var clustermap: [32]u16 = undefined;
        var text_props: [32]u16 = undefined;
        var glyph_indices: [64]u16 = undefined;
        var glyph_props: [64]u16 = undefined;
        var actual: c.UINT32 = 0;

        if (f.analyzer.*.lpVtbl.*.GetGlyphs.?(
            f.analyzer,
            &utf16,
            @intCast(u16_len),
            face,
            0,
            0,
            &sink.script,
            std.unicode.utf8ToUtf16LeStringLiteral("en-us"),
            null,
            null,
            null,
            0,
            glyph_indices.len,
            &clustermap,
            @ptrCast(&text_props),
            &glyph_indices,
            @ptrCast(&glyph_props),
            &actual,
        ) < 0 or actual == 0) return null;

        var advances: [64]f32 = undefined;
        var offsets: [64]c.DWRITE_GLYPH_OFFSET = undefined;
        var em = f.em;
        if (f.analyzer.*.lpVtbl.*.GetGlyphPlacements.?(
            f.analyzer,
            &utf16,
            &clustermap,
            @ptrCast(&text_props),
            @intCast(u16_len),
            &glyph_indices,
            @ptrCast(&glyph_props),
            actual,
            face,
            em,
            0,
            0,
            &sink.script,
            std.unicode.utf8ToUtf16LeStringLiteral("en-us"),
            null,
            null,
            0,
            &advances,
            &offsets,
        ) < 0) return null;

        var total_adv: f32 = 0;
        for (advances[0..actual]) |a| total_adv += a;
        const room: f32 = @floatFromInt(f.cell_w * @max(1, cells));
        if (total_adv > room and total_adv > 0.0) {
            em *= room / total_adv;
            _ = f.analyzer.*.lpVtbl.*.GetGlyphPlacements.?(
                f.analyzer,
                &utf16,
                &clustermap,
                @ptrCast(&text_props),
                @intCast(u16_len),
                &glyph_indices,
                @ptrCast(&glyph_props),
                actual,
                face,
                em,
                0,
                0,
                &sink.script,
                std.unicode.utf8ToUtf16LeStringLiteral("en-us"),
                null,
                null,
                0,
                &advances,
                &offsets,
            );
        }

        var run = std.mem.zeroes(c.DWRITE_GLYPH_RUN);
        run.fontFace = face;
        run.fontEmSize = em;
        run.glyphCount = actual;
        run.glyphIndices = &glyph_indices;
        run.glyphAdvances = &advances;
        run.glyphOffsets = &offsets;
        return f.rasterizeGlyphRun(&run, true);
    }

    /// Rasterises a character; null means there is nothing to draw.
    pub fn rasterize(f: *Font, cp: u21, style: Style, cells: u32) !?Bitmap {
        var face = f.faces[@intFromEnum(style)];
        var owned = false;
        defer if (owned) com.release(face);
        if (glyphIndex(face, cp) == 0) if (f.fallbackFace(cp, style)) |fb| {
            face = fb;
            owned = true;
        };
        var em = f.em;
        if (owned) {
            // Fallback fonts are rarely designed for this cell: shrink wide glyphs to fit.
            const room: f32 = @floatFromInt(f.cell_w * cells);
            const adv = f.advance(face, cp, em);
            if (adv > room) em *= room / adv;
        }
        const g = glyphIndex(face, cp);
        if (g == 0) return null;
        return f.rasterizeRun(face, em, g, cp >= 0x2000);
    }

    pub fn rasterizeGlyphId(f: *Font, gid: u32, style: Style, _: u32) !?Bitmap {
        const face = f.faces[@intFromEnum(style)];
        if (gid == 0 or gid > 0xFFFF) return null;
        return f.rasterizeRun(face, f.em, @intCast(gid), false);
    }

    pub fn shapeRun(f: *Font, cps: []const u21, style: Style, col_offset: usize, out: *std.ArrayList(render.ShapedGlyph)) !bool {
        if (!f.ligatures or cps.len < 2 or cps.len > 256 or f.analyzer == null) return false;
        const face = f.faces[@intFromEnum(style)];
        var utf16: [256]u16 = undefined;
        for (cps, 0..) |cp, i| {
            if (cp >= 0x10000) return false;
            utf16[i] = @intCast(cp);
        }
        const len: c.UINT32 = @intCast(cps.len);

        var src: RunSource = .{ .text = &utf16, .len = len };
        var sink: ScriptSink = .{};
        if (f.analyzer.*.lpVtbl.*.AnalyzeScript.?(f.analyzer, &src.base, 0, len, &sink.base) < 0) return false;

        var feat_items = [_]c.DWRITE_FONT_FEATURE{
            .{ .nameTag = c.DWRITE_FONT_FEATURE_TAG_STANDARD_LIGATURES, .parameter = 1 },
            .{ .nameTag = c.DWRITE_FONT_FEATURE_TAG_CONTEXTUAL_ALTERNATES, .parameter = 1 },
            .{ .nameTag = c.DWRITE_FONT_FEATURE_TAG_CONTEXTUAL_LIGATURES, .parameter = 1 },
        };
        var typo: c.DWRITE_TYPOGRAPHIC_FEATURES = .{
            .features = &feat_items,
            .featureCount = feat_items.len,
        };
        var feat_ptrs = [_][*c]const c.DWRITE_TYPOGRAPHIC_FEATURES{&typo};
        const range_lens = [_]c.UINT32{len};

        var clustermap: [256]u16 = undefined;
        var text_props: [256]u16 = undefined;
        var glyph_indices: [512]u16 = undefined;
        var glyph_props: [512]u16 = undefined;
        var actual: c.UINT32 = 0;

        const hr = f.analyzer.*.lpVtbl.*.GetGlyphs.?(
            f.analyzer,
            &utf16,
            len,
            face,
            0,
            0,
            &sink.script,
            std.unicode.utf8ToUtf16LeStringLiteral("en-us"),
            null,
            &feat_ptrs,
            &range_lens,
            1,
            glyph_indices.len,
            &clustermap,
            @ptrCast(&text_props),
            &glyph_indices,
            @ptrCast(&glyph_props),
            &actual,
        );
        if (hr < 0 or actual == 0) return false;

        var shaped = actual != len;
        if (!shaped) {
            for (0..actual) |i| {
                if (glyph_indices[i] != glyphIndex(face, cps[i])) {
                    shaped = true;
                    break;
                }
            }
        }
        if (!shaped) return false;

        const fh: u32 = @truncate(@intFromPtr(face) >> 4);
        var gi: usize = 0;
        while (gi < actual) {
            var cl_start: usize = cps.len;
            var cl_end: usize = 0;
            for (0..cps.len) |ci| {
                if (clustermap[ci] == gi) {
                    if (ci < cl_start) cl_start = ci;
                    cl_end = ci + 1;
                }
            }
            if (cl_start >= cps.len) {
                // Skip extra glyphs belonging to an earlier cluster.
                gi += 1;
                continue;
            }
            var end_ci = cl_end;
            while (end_ci < cps.len and clustermap[end_ci] == gi) : (end_ci += 1) {}
            const span: u32 = @intCast(@max(1, end_ci -| cl_start));
            try out.append(f.gpa, .{
                .gid = glyph_indices[gi],
                .face_hash = fh,
                .col_start = col_offset + cl_start,
                .span = span,
                .x_off = 0,
                .y_off = 0,
            });
            gi += 1;
        }
        return true;
    }

    fn fallbackFace(f: *Font, cp: u21, style: Style) ?[*c]c.IDWriteFontFace {
        var src: Source = .{};
        src.len = if (cp >= 0x10000) 2 else 1;
        if (src.len == 2) {
            src.text[0] = @intCast(0xd800 + ((@as(u32, cp) - 0x10000) >> 10));
            src.text[1] = @intCast(0xdc00 + ((@as(u32, cp) - 0x10000) & 0x3ff));
        } else src.text[0] = @intCast(cp);
        var mapped: c.UINT32 = 0;
        var font: [*c]c.IDWriteFont = null;
        var scale: f32 = 1;
        const hr = f.fallback.*.lpVtbl.*.MapCharacters.?(f.fallback, &src.base, 0, src.len, f.collection, f.family.ptr, weight(style), slant(style), c.DWRITE_FONT_STRETCH_NORMAL, &mapped, &font, &scale);
        if (hr < 0 or font == null) return null;
        defer com.release(font);
        var face: [*c]c.IDWriteFontFace = null;
        if (font.*.lpVtbl.*.CreateFontFace.?(font, &face) < 0) return null;
        return face;
    }
};

/// Minimal stack-allocated IDWriteTextAnalysisSource holding one character.
const Source = extern struct {
    base: c.IDWriteTextAnalysisSource = .{ .lpVtbl = @constCast(&vtbl) },
    text: [2]u16 = @splat(0),
    len: u32 = 0,

    const This = [*c]c.IDWriteTextAnalysisSource;
    const vtbl: c.IDWriteTextAnalysisSourceVtbl = .{
        .QueryInterface = query,
        .AddRef = addRef,
        .Release = addRef,
        .GetTextAtPosition = textAt,
        .GetTextBeforePosition = textBefore,
        .GetParagraphReadingDirection = direction,
        .GetLocaleName = locale,
        .GetNumberSubstitution = substitution,
    };

    fn query(_: This, _: [*c]const c.IID, out: [*c]?*anyopaque) callconv(.c) c.HRESULT {
        out.* = null;
        return @bitCast(@as(u32, 0x80004002));
    }
    fn addRef(_: This) callconv(.c) c.ULONG {
        return 1;
    }
    fn textAt(this: This, pos: c.UINT32, text: [*c][*c]const c.WCHAR, len: [*c]c.UINT32) callconv(.c) c.HRESULT {
        const s: *Source = @ptrCast(@alignCast(this));
        text.* = if (pos < s.len) @ptrCast(&s.text[pos]) else null;
        len.* = s.len -| pos;
        return 0;
    }
    fn textBefore(_: This, _: c.UINT32, text: [*c][*c]const c.WCHAR, len: [*c]c.UINT32) callconv(.c) c.HRESULT {
        text.* = null;
        len.* = 0;
        return 0;
    }
    fn direction(_: This) callconv(.c) c.DWRITE_READING_DIRECTION {
        return c.DWRITE_READING_DIRECTION_LEFT_TO_RIGHT;
    }
    fn locale(_: This, _: c.UINT32, len: [*c]c.UINT32, name: [*c][*c]const c.WCHAR) callconv(.c) c.HRESULT {
        name.* = std.unicode.utf8ToUtf16LeStringLiteral("en-us");
        len.* = 2;
        return 0;
    }
    fn substitution(_: This, _: c.UINT32, len: [*c]c.UINT32, sub: [*c][*c]c.IDWriteNumberSubstitution) callconv(.c) c.HRESULT {
        sub.* = null;
        len.* = 2;
        return 0;
    }
};

const RunSource = extern struct {
    base: c.IDWriteTextAnalysisSource = .{ .lpVtbl = @constCast(&vtbl) },
    text: [*]const u16,
    len: u32,

    const This = [*c]c.IDWriteTextAnalysisSource;
    const vtbl: c.IDWriteTextAnalysisSourceVtbl = .{
        .QueryInterface = Source.query,
        .AddRef = Source.addRef,
        .Release = Source.addRef,
        .GetTextAtPosition = textAt,
        .GetTextBeforePosition = textBefore,
        .GetParagraphReadingDirection = Source.direction,
        .GetLocaleName = Source.locale,
        .GetNumberSubstitution = Source.substitution,
    };

    fn textAt(this: This, pos: c.UINT32, text: [*c][*c]const c.WCHAR, len: [*c]c.UINT32) callconv(.c) c.HRESULT {
        const s: *RunSource = @ptrCast(@alignCast(this));
        text.* = if (pos < s.len) @ptrCast(s.text + pos) else null;
        len.* = s.len -| pos;
        return 0;
    }
    fn textBefore(_: This, _: c.UINT32, text: [*c][*c]const c.WCHAR, len: [*c]c.UINT32) callconv(.c) c.HRESULT {
        text.* = null;
        len.* = 0;
        return 0;
    }
};

const ScriptSink = extern struct {
    base: c.IDWriteTextAnalysisSink = .{ .lpVtbl = @constCast(&vtbl) },
    script: c.DWRITE_SCRIPT_ANALYSIS = std.mem.zeroes(c.DWRITE_SCRIPT_ANALYSIS),

    const This = [*c]c.IDWriteTextAnalysisSink;
    const vtbl: c.IDWriteTextAnalysisSinkVtbl = .{
        .QueryInterface = query,
        .AddRef = addRef,
        .Release = addRef,
        .SetScriptAnalysis = setScript,
        .SetLineBreakpoints = setBreaks,
        .SetBidiLevel = setBidi,
        .SetNumberSubstitution = setSub,
    };

    fn query(_: This, _: [*c]const c.IID, out: [*c]?*anyopaque) callconv(.c) c.HRESULT {
        out.* = null;
        return @bitCast(@as(u32, 0x80004002));
    }
    fn addRef(_: This) callconv(.c) c.ULONG {
        return 1;
    }
    fn setScript(this: This, pos: c.UINT32, _: c.UINT32, sa: [*c]const c.DWRITE_SCRIPT_ANALYSIS) callconv(.c) c.HRESULT {
        if (pos == 0 and sa != null) {
            const s: *ScriptSink = @ptrCast(@alignCast(this));
            s.script = sa.*;
        }
        return 0;
    }
    fn setBreaks(_: This, _: c.UINT32, _: c.UINT32, _: ?*const c.DWRITE_LINE_BREAKPOINT) callconv(.c) c.HRESULT {
        return 0;
    }
    fn setBidi(_: This, _: c.UINT32, _: c.UINT32, _: c.UINT8, _: c.UINT8) callconv(.c) c.HRESULT {
        return 0;
    }
    fn setSub(_: This, _: c.UINT32, _: c.UINT32, _: [*c]c.IDWriteNumberSubstitution) callconv(.c) c.HRESULT {
        return 0;
    }
};

test "DirectWrite rasterizes ASCII glyph and color emoji" {
    var f = try Font.init(std.testing.allocator, "Consolas", 16.0);
    defer f.deinit();

    const bm_a = (try f.rasterize('A', .regular, 1)).?;
    try std.testing.expect(!bm_a.color);
    try std.testing.expect(bm_a.w > 0 and bm_a.h > 0);

    if (try f.rasterize(0x1F600, .regular, 2)) |bm_e| {
        try std.testing.expect(bm_e.color);
        try std.testing.expect(bm_e.w > 0 and bm_e.h > 0);
        try std.testing.expectEqual(@as(usize, bm_e.w) * @as(usize, bm_e.h) * 4, bm_e.data.len);
        var nonzero = false;
        for (bm_e.data) |b| if (b != 0) {
            nonzero = true;
            break;
        };
        try std.testing.expect(nonzero);
    }
}

test "DirectWrite shapeRun handles ligature sequences cleanly" {
    var f = try Font.init(std.testing.allocator, "Consolas", 16.0);
    defer f.deinit();
    var out: std.ArrayList(render.ShapedGlyph) = .empty;
    defer out.deinit(std.testing.allocator);
    _ = try f.shapeRun(&.{ '-', '>' }, .regular, 0, &out);
    _ = try f.shapeRun(&.{ '!', '=' }, .regular, 0, &out);
}

test "DirectWrite rasterizeCluster handles ZWJ and flag emoji" {
    var f = try Font.init(std.testing.allocator, "Consolas", 16.0);
    defer f.deinit();
    if (try f.rasterizeCluster(&.{ 0x1F469, 0x200D, 0x1F4BB }, .regular, 2)) |bm| {
        try std.testing.expect(bm.color);
        try std.testing.expect(bm.w > 0 and bm.h > 0);
        try std.testing.expectEqual(@as(usize, bm.w) * @as(usize, bm.h) * 4, bm.data.len);
        var nonzero = false;
        for (bm.data) |b| if (b != 0) {
            nonzero = true;
            break;
        };
        try std.testing.expect(nonzero);
    }
    if (try f.rasterizeCluster(&.{ 0x1F44D, 0x1F3FD }, .regular, 2)) |bm| {
        try std.testing.expect(bm.color);
        try std.testing.expect(bm.w > 0 and bm.h > 0);
        try std.testing.expectEqual(@as(usize, bm.w) * @as(usize, bm.h) * 4, bm.data.len);
    }
    // Windows Segoe UI Emoji deliberately renders regional flags as monochrome letters.
    if (try f.rasterizeCluster(&.{ 0x1F1FA, 0x1F1E6 }, .regular, 2)) |bm| {
        try std.testing.expect(bm.w > 0 and bm.h > 0);
        const bpp: usize = if (bm.color) 4 else 3;
        try std.testing.expectEqual(@as(usize, bm.w) * @as(usize, bm.h) * bpp, bm.data.len);
    }
    // Non-emoji combining sequence must return null so fallback loop runs.
    try std.testing.expect((try f.rasterizeCluster(&.{ 'e', 0x0301 }, .regular, 1)) == null);
}

test "DirectWrite initWithOptions supports antialias, hinting, and thickness" {
    for ([_]Antialias{ .lcd, .grayscale, .none }) |aa| {
        for ([_]Hinting{ .none, .slight, .medium, .full }) |hi| {
            for ([_]f32{ -0.5, 0.0, 0.8 }) |th| {
                var f = try Font.initWithOptions(std.testing.allocator, "Consolas", null, null, null, 16.0, 0, 0, .{
                    .antialias = aa,
                    .hinting = hi,
                    .thickness = th,
                });
                defer f.deinit();
                const bm = (try f.rasterize('H', .regular, 1)).?;
                try std.testing.expect(!bm.color);
                try std.testing.expect(bm.w > 0 and bm.h > 0);
            }
        }
    }
}
