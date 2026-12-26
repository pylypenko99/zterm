//! DirectWrite font loading, system fallback and glyph rasterisation.
const std = @import("std");
const c = @import("c");
const com = @import("com.zig");

const Style = @import("render").FontStyle;
const Bitmap = @import("render").Bitmap;

pub const Font = struct {
    gpa: std.mem.Allocator,
    factory: [*c]c.IDWriteFactory2,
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
    scratch: std.ArrayList(u8) = .empty,

    /// `px` is the em size in physical pixels.
    pub fn init(gpa: std.mem.Allocator, name: []const u8, px: f32) !Font {
        return initEx(gpa, name, null, null, null, px, 0, 0);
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
        const family = try std.unicode.utf8ToUtf16LeAllocZ(gpa, name);
        errdefer gpa.free(family);
        var raw: [*c]c.IUnknown = null;
        try com.check(c.DWriteCreateFactory(c.DWRITE_FACTORY_TYPE_SHARED, &com.IID_IDWriteFactory2, &raw));
        var f: Font = .{ .gpa = gpa, .factory = @ptrCast(@alignCast(raw)), .family = family, .em = px };
        const v = f.factory.*.lpVtbl;
        try com.check(v.*.GetSystemFontFallback.?(f.factory, &f.fallback));
        try com.check(v.*.GetSystemFontCollection.?(f.factory, &f.collection, 0));
        const overrides = [4]?[]const u8{ null, bold, italic, bold_italic };
        for (&f.faces, 0..) |*face, i| face.* = try f.loadFace(@enumFromInt(i), overrides[i]);
        f.measure(offset_x, offset_y);
        return f;
    }

    pub fn deinit(f: *Font) void {
        for (f.faces) |x| com.release(x);
        com.release(f.collection);
        com.release(f.fallback);
        com.release(f.factory);
        f.scratch.deinit(f.gpa);
        f.gpa.free(f.family);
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
        var g = glyphIndex(face, cp);
        var run = std.mem.zeroes(c.DWRITE_GLYPH_RUN);
        run.fontFace = face;
        run.fontEmSize = em;
        run.glyphCount = 1;
        run.glyphIndices = &g;
        var a: [*c]c.IDWriteGlyphRunAnalysis = null;
        try com.check(f.factory.*.lpVtbl.*.CreateGlyphRunAnalysis.?(f.factory, &run, 1, null, c.DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC, c.DWRITE_MEASURING_MODE_NATURAL, 0, 0, &a));
        defer com.release(a);
        var b: c.RECT = undefined;
        try com.check(a.*.lpVtbl.*.GetAlphaTextureBounds.?(a, c.DWRITE_TEXTURE_CLEARTYPE_3x1, &b));
        if (b.right <= b.left or b.bottom <= b.top) return null;
        const w: u32 = @intCast(b.right - b.left);
        const h: u32 = @intCast(b.bottom - b.top);
        try f.scratch.resize(f.gpa, w * h * 3);
        try com.check(a.*.lpVtbl.*.CreateAlphaTexture.?(a, c.DWRITE_TEXTURE_CLEARTYPE_3x1, &b, f.scratch.items.ptr, @intCast(f.scratch.items.len)));
        return .{ .x = b.left, .y = b.top, .w = w, .h = h, .data = f.scratch.items };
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