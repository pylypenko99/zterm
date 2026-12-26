//! Shared FreeType + fontconfig + HarfBuzz font cache with LCD, grayscale or monochrome glyphs,
//! BGRA color emoji (`FT_LOAD_COLOR`), and fast ligature shaping.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const c = @import("c");
const render = @import("render");

pub const Style = render.FontStyle;
pub const Bitmap = render.Bitmap;

const CachedBitmap = struct {
    x: i32,
    y: i32,
    w: u32,
    h: u32,
    color: bool,
    data: []u8,
};

pub const Hinting = enum(u8) {
    none,
    slight,
    medium,
    full,
};

pub const Antialias = enum(u8) {
    /// Subpixel masks with separate red, green and blue coverage.
    lcd,
    /// One coverage value for all channels, so edges stay neutral.
    grayscale,
    /// Every pixel is either on or off.
    none,

    fn renderMode(a: Antialias) c.FT_Render_Mode {
        return switch (a) {
            .lcd => c.FT_RENDER_MODE_LCD,
            .grayscale => c.FT_RENDER_MODE_NORMAL,
            .none => c.FT_RENDER_MODE_MONO,
        };
    }

    fn loadFlags(a: Antialias, h: Hinting) c.FT_Int32 {
        return switch (h) {
            .none => @intCast(c.FT_LOAD_NO_HINTING | c.FT_LOAD_NO_AUTOHINT),
            .slight => @intCast(c.FT_LOAD_TARGET_LIGHT),
            .medium => @intCast(c.FT_LOAD_TARGET_NORMAL | c.FT_LOAD_FORCE_AUTOHINT),
            .full => @intCast(switch (a) {
                .lcd => c.FT_LOAD_TARGET_LCD,
                .grayscale => c.FT_LOAD_TARGET_NORMAL,
                .none => c.FT_LOAD_TARGET_MONO,
            }),
        };
    }
};

pub const FontSpec = struct {
    normal: []const u8,
    bold: ?[]const u8 = null,
    italic: ?[]const u8 = null,
    bold_italic: ?[]const u8 = null,
    offset_x: i32 = 0,
    offset_y: i32 = 0,
    antialias: Antialias = .grayscale,
    hinting: Hinting = .full,
    thickness: f32 = 0.0,
};

const CacheKey = struct {
    family: []u8,
    bold: []const u8,
    italic: []const u8,
    bold_italic: []const u8,
    offset_x: i32,
    offset_y: i32,
    px_i32: i32,
    antialias: Antialias,
    hinting: Hinting,
    thickness_26_6: i32,
};

const CacheKeyCtx = struct {
    pub fn hash(_: CacheKeyCtx, k: CacheKey) u64 {
        var h = std.hash.Wyhash.init(0x517cc1b727220a95);
        h.update(k.family);
        h.update(&.{0});
        h.update(k.bold);
        h.update(&.{0});
        h.update(k.italic);
        h.update(&.{0});
        h.update(k.bold_italic);
        h.update(std.mem.asBytes(&k.offset_x));
        h.update(std.mem.asBytes(&k.offset_y));
        h.update(std.mem.asBytes(&k.px_i32));
        h.update(&.{ @backingInt(k.antialias), @backingInt(k.hinting) });
        h.update(std.mem.asBytes(&k.thickness_26_6));
        return h.final();
    }
    pub fn eql(_: CacheKeyCtx, a: CacheKey, b: CacheKey) bool {
        return a.px_i32 == b.px_i32 and
            a.antialias == b.antialias and
            a.hinting == b.hinting and
            a.thickness_26_6 == b.thickness_26_6 and
            a.offset_x == b.offset_x and
            a.offset_y == b.offset_y and
            std.mem.eql(u8, a.family, b.family) and
            std.mem.eql(u8, a.bold, b.bold) and
            std.mem.eql(u8, a.italic, b.italic) and
            std.mem.eql(u8, a.bold_italic, b.bold_italic);
    }
};

pub const SharedFont = struct {
    cache: *FontCache,
    family: [:0]u8,
    style_families: [4]?[:0]u8 = @splat(null),
    offset_x: i32 = 0,
    offset_y: i32 = 0,
    px_i32: i32,
    antialias: Antialias,
    hinting: Hinting,
    thickness_26_6: i32,
    pixel_size: f32,
    faces: [4]c.FT_Face,
    hb_fonts: [4]?*c.hb_font_t = @splat(null),
    hb_buf: ?*c.hb_buffer_t = null,
    fallbacks: std.StringHashMapUnmanaged(c.FT_Face) = .empty,
    /// Non-owning cached pointer to a color emoji face owned by `fallbacks`.
    emoji_face: ?c.FT_Face = null,
    ascii_bitmaps: [4][128]?CachedBitmap = @splat(@splat(null)),
    bitmaps: std.AutoHashMapUnmanaged(u64, CachedBitmap) = .empty,
    refcount: usize = 1,
    cell_w: u32,
    cell_h: u32,
    baseline: i32,
    underline_y: i32,
    strike_y: i32,
    line_h: u32,
    scratch: std.ArrayList(u8) = .empty,
    max_cached_glyphs: usize = 8192,

    fn deinit(sf: *SharedFont) void {
        const gpa = sf.cache.gpa;
        for (&sf.ascii_bitmaps) |*row| {
            for (row) |*slot| {
                if (slot.*) |cb| gpa.free(cb.data);
                slot.* = null;
            }
        }
        var bit = sf.bitmaps.valueIterator();
        while (bit.next()) |b| gpa.free(b.data);
        sf.bitmaps.deinit(gpa);
        if (sf.hb_buf) |hb| c.hb_buffer_destroy(hb);
        for (sf.hb_fonts, 0..) |hf, i| {
            if (hf == null) continue;
            var dup = false;
            for (0..i) |j| if (sf.hb_fonts[j] == hf) {
                dup = true;
                break;
            };
            if (!dup) c.hb_font_destroy(hf);
        }
        var it = sf.fallbacks.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != null) _ = c.FT_Done_Face(e.value_ptr.*);
            const k = e.key_ptr.*;
            gpa.free(k.ptr[0 .. k.len + 1]);
        }
        sf.fallbacks.deinit(gpa);
        for (sf.faces, 0..) |face, i| {
            if (face == null) continue;
            var dup = false;
            for (0..i) |j| if (sf.faces[j] == face) {
                dup = true;
                break;
            };
            if (!dup) _ = c.FT_Done_Face(face);
        }
        sf.scratch.deinit(gpa);
        for (sf.style_families) |maybe_sf| {
            if (maybe_sf) |s| gpa.free(s);
        }
        gpa.free(sf.family);
        gpa.destroy(sf);
    }

    fn faceHash(face: c.FT_Face) u32 {
        const addr: usize = @intFromPtr(face);
        return @truncate(addr ^ (addr >> 16));
    }

    fn loadFaceSize(face: c.FT_Face, px: f32) void {
        const target: i32 = @intFromFloat(@round(@max(6.0, px)));
        if (c.FT_Set_Pixel_Sizes(face, 0, @intCast(target)) == 0) return;
        if (face.*.num_fixed_sizes > 0 and face.*.available_sizes != null) {
            var best: c_int = 0;
            var best_diff: i32 = std.math.maxInt(i32);
            const n: usize = @intCast(face.*.num_fixed_sizes);
            for (0..n) |i| {
                const h: i32 = @intCast(face.*.available_sizes[i].height);
                const diff: i32 = @intCast(@abs(h - target));
                if (diff < best_diff) {
                    best_diff = diff;
                    best = @intCast(i);
                }
            }
            _ = c.FT_Select_Size(face, best);
        }
    }

    fn matchFont(gpa: std.mem.Allocator, family: [:0]const u8, style: Style, cp: ?u21, prefer_color: bool) ![:0]u8 {
        const pat = c.FcPatternCreate() orelse return error.FontConfig;
        defer c.FcPatternDestroy(pat);
        _ = c.FcPatternAddString(pat, c.FC_FAMILY, @ptrCast(family.ptr));
        if (prefer_color) {
            _ = c.FcPatternAddBool(pat, c.FC_COLOR, c.FcTrue);
        } else {
            const weight: c_int = if (style == .bold or style == .bold_italic) c.FC_WEIGHT_BOLD else c.FC_WEIGHT_REGULAR;
            const slant: c_int = if (style == .italic or style == .bold_italic) c.FC_SLANT_ITALIC else c.FC_SLANT_ROMAN;
            _ = c.FcPatternAddInteger(pat, c.FC_WEIGHT, weight);
            _ = c.FcPatternAddInteger(pat, c.FC_SLANT, slant);
        }
        _ = c.FcPatternAddDouble(pat, c.FC_PIXEL_SIZE, 16.0);
        if (cp) |code| {
            const cs = c.FcCharSetCreate() orelse return error.FontConfig;
            defer c.FcCharSetDestroy(cs);
            _ = c.FcCharSetAddChar(cs, code);
            _ = c.FcPatternAddCharSet(pat, c.FC_CHARSET, cs);
        }
        _ = c.FcConfigSubstitute(null, pat, c.FcMatchPattern);
        c.FcDefaultSubstitute(pat);
        var res: c.FcResult = c.FcResultMatch;
        const match = c.FcFontMatch(null, pat, &res) orelse return error.NoMatch;
        defer c.FcPatternDestroy(match);
        var file: [*c]c.FcChar8 = null;
        if (c.FcPatternGetString(match, c.FC_FILE, 0, &file) != c.FcResultMatch or file == null) return error.NoFile;
        return gpa.dupeSentinel(u8, std.mem.span(@as([*:0]const u8, @ptrCast(file))), 0);
    }

    fn openFallbackPath(sf: *SharedFont, path: [:0]u8) ?c.FT_Face {
        const gpa = sf.cache.gpa;
        if (sf.fallbacks.get(path)) |cached| {
            gpa.free(path);
            return cached;
        }
        var face: c.FT_Face = null;
        if (c.FT_New_Face(sf.cache.ft, path.ptr, 0, &face) != 0) {
            gpa.free(path);
            return null;
        }
        loadFaceSize(face, sf.pixel_size);
        sf.fallbacks.put(gpa, path, face) catch {
            _ = c.FT_Done_Face(face);
            gpa.free(path);
            return null;
        };
        return face;
    }

    fn fallbackFace(sf: *SharedFont, cp: u21, style: Style) ?c.FT_Face {
        sf.cache.ensureFontconfig();
        const gpa = sf.cache.gpa;
        const path = matchFont(gpa, sf.family, style, cp, false) catch return null;
        return sf.openFallbackPath(path);
    }

    fn colorEmojiFace(sf: *SharedFont, cp: u21) ?c.FT_Face {
        if (sf.emoji_face) |ef| {
            if (c.FT_Get_Char_Index(ef, cp) != 0) return ef;
        }
        sf.cache.ensureFontconfig();
        const path = matchFont(sf.cache.gpa, "emoji", .regular, cp, true) catch return null;
        const face = sf.openFallbackPath(path) orelse return null;
        if ((face.*.face_flags & c.FT_FACE_FLAG_COLOR) == 0 or c.FT_Get_Char_Index(face, cp) == 0) return null;
        if (sf.emoji_face == null) sf.emoji_face = face;
        return face;
    }

    fn rasterizeFaceGlyph(sf: *SharedFont, face: c.FT_Face, gid: u32, cells: u32, color_emoji: bool) !?Bitmap {
        const gpa = sf.cache.gpa;
        const has_color = color_emoji and (face.*.face_flags & c.FT_FACE_FLAG_COLOR) != 0;
        const slot = face.*.glyph;
        if (has_color) {
            if (c.FT_Load_Glyph(face, gid, c.FT_LOAD_COLOR | c.FT_LOAD_RENDER) != 0) {
                if (c.FT_Load_Glyph(face, gid, c.FT_LOAD_RENDER) != 0) return null;
            }
        } else {
            const load_flags = sf.antialias.loadFlags(sf.hinting);
            if (c.FT_Load_Glyph(face, gid, load_flags) != 0) {
                if (c.FT_Load_Glyph(face, gid, c.FT_LOAD_DEFAULT) != 0) return null;
            }
            if (sf.thickness_26_6 != 0 and slot.*.format == c.FT_GLYPH_FORMAT_OUTLINE) {
                _ = c.FT_Outline_Embolden(&slot.*.outline, sf.thickness_26_6);
                c.FT_Outline_Translate(&slot.*.outline, -@divTrunc(sf.thickness_26_6, 2), -@divTrunc(sf.thickness_26_6, 2));
            }
            if (slot.*.format != c.FT_GLYPH_FORMAT_BITMAP) {
                if (c.FT_Render_Glyph(slot, sf.antialias.renderMode()) != 0) return null;
            }
        }
        const bm = slot.*.bitmap;
        if (bm.width == 0 or bm.rows == 0 or bm.buffer == null) return null;

        const pitch: usize = @intCast(@abs(bm.pitch));
        if (bm.pixel_mode == c.FT_PIXEL_MODE_BGRA) {
            const src_w: u32 = bm.width;
            const src_h: u32 = bm.rows;
            const max_w: u32 = @max(1, sf.cell_w * @max(1, cells));
            const max_h: u32 = @max(1, sf.cell_h);
            var dst_w = src_w;
            var dst_h = src_h;
            if (dst_w > max_w or dst_h > max_h) {
                const sw = @as(f32, @floatFromInt(max_w)) / @as(f32, @floatFromInt(src_w));
                const sh = @as(f32, @floatFromInt(max_h)) / @as(f32, @floatFromInt(src_h));
                const sc = @min(sw, sh);
                dst_w = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(src_w)) * sc))));
                dst_h = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(src_h)) * sc))));
            }
            try sf.scratch.resize(gpa, dst_w * dst_h * 4);
            for (0..dst_h) |dy| {
                const sy0 = (dy * src_h) / dst_h;
                const sy1 = @max(sy0 + 1, ((dy + 1) * src_h) / dst_h);
                for (0..dst_w) |dx| {
                    const sx0 = (dx * src_w) / dst_w;
                    const sx1 = @max(sx0 + 1, ((dx + 1) * src_w) / dst_w);
                    var sr: u32 = 0;
                    var sg: u32 = 0;
                    var sb: u32 = 0;
                    var sa: u32 = 0;
                    var cnt: u32 = 0;
                    var sy = sy0;
                    while (sy < sy1 and sy < src_h) : (sy += 1) {
                        const row_ptr = bm.buffer + sy * pitch;
                        var sx = sx0;
                        while (sx < sx1 and sx < src_w) : (sx += 1) {
                            const b = row_ptr[sx * 4];
                            const g = row_ptr[sx * 4 + 1];
                            const r = row_ptr[sx * 4 + 2];
                            const a = row_ptr[sx * 4 + 3];
                            sb += b;
                            sg += g;
                            sr += r;
                            sa += a;
                            cnt += 1;
                        }
                    }
                    if (cnt == 0) cnt = 1;
                    var ar = sr / cnt;
                    var ag = sg / cnt;
                    var ab = sb / cnt;
                    const aa = sa / cnt;
                    // FreeType BGRA bitmaps are premultiplied; shm and egl blend straight RGBA.
                    if (aa > 0 and aa < 255) {
                        ar = @min(255, (ar * 255 + aa / 2) / aa);
                        ag = @min(255, (ag * 255 + aa / 2) / aa);
                        ab = @min(255, (ab * 255 + aa / 2) / aa);
                    }
                    const di = (dy * dst_w + dx) * 4;
                    sf.scratch.items[di] = @intCast(ar);
                    sf.scratch.items[di + 1] = @intCast(ag);
                    sf.scratch.items[di + 2] = @intCast(ab);
                    sf.scratch.items[di + 3] = @intCast(aa);
                }
            }
            const x_off: i32 = @divTrunc(@as(i32, @intCast(max_w)) - @as(i32, @intCast(dst_w)), 2);
            const y_off: i32 = -sf.baseline + @divTrunc(@as(i32, @intCast(max_h)) - @as(i32, @intCast(dst_h)), 2);
            return .{
                .x = x_off,
                .y = y_off,
                .w = dst_w,
                .h = dst_h,
                .color = true,
                .data = sf.scratch.items[0 .. dst_w * dst_h * 4],
            };
        }

        var w: u32 = bm.width;
        const h: u32 = bm.rows;
        const is_lcd = bm.pixel_mode == c.FT_PIXEL_MODE_LCD;
        if (is_lcd) w = bm.width / 3;
        if (w == 0 or h == 0) return null;

        try sf.scratch.resize(gpa, w * h * 3);
        for (0..h) |y| {
            const src_row = bm.buffer + y * pitch;
            const dst_row = sf.scratch.items[y * w * 3 ..][0 .. w * 3];
            expandMaskRow(dst_row, src_row[0..pitch], bm.pixel_mode, sf.antialias);
        }

        return .{
            .x = slot.*.bitmap_left,
            .y = -slot.*.bitmap_top,
            .w = w,
            .h = h,
            .color = false,
            .data = sf.scratch.items[0 .. w * h * 3],
        };
    }

    fn ensureStyleFace(sf: *SharedFont, style: Style) c.FT_Face {
        const i = @backingInt(style);
        if (sf.faces[i] != null) return sf.faces[i];
        const fam: [:0]const u8 = sf.style_families[i] orelse sf.family;
        if (sf.cache.openFaceByStyle(fam, style)) |face| {
            SharedFont.loadFaceSize(face, sf.pixel_size);
            sf.faces[i] = face;
            sf.hb_fonts[i] = c.hb_ft_font_create_referenced(face);
            return face;
        }
        sf.faces[i] = sf.faces[0];
        sf.hb_fonts[i] = sf.hb_fonts[0];
        return sf.faces[0];
    }

    pub fn rasterize(sf: *SharedFont, cp: u21, style: Style, cells: u32, color_emoji: bool) !?Bitmap {
        const sidx = @backingInt(style);
        if (cp < 128 and cells == 1 and !color_emoji) {
            if (sf.ascii_bitmaps[sidx][cp]) |cb| {
                return .{ .x = cb.x, .y = cb.y, .w = cb.w, .h = cb.h, .color = cb.color, .data = cb.data };
            }
        }
        const key: u64 = @as(u64, cp) | (@as(u64, sidx) << 21) | (@as(u64, @min(cells, 7)) << 23) | (@as(u64, @intFromBool(color_emoji)) << 26);
        if (!(cp < 128 and cells == 1 and !color_emoji)) {
            if (sf.bitmaps.get(key)) |cb| {
                if (cb.w == 0 or cb.h == 0) return null;
                return .{ .x = cb.x, .y = cb.y, .w = cb.w, .h = cb.h, .color = cb.color, .data = cb.data };
            }
        }
        var face: c.FT_Face = null;
        var gid: u32 = 0;
        if (color_emoji and isEmojiPresentation(cp)) {
            if (sf.colorEmojiFace(cp)) |ef| {
                face = ef;
                gid = c.FT_Get_Char_Index(ef, cp);
            }
        }
        if (gid == 0) {
            face = sf.ensureStyleFace(style);
            gid = c.FT_Get_Char_Index(face, cp);
        }
        if (gid == 0) {
            if (sf.fallbackFace(cp, style)) |fb| {
                face = fb;
                gid = c.FT_Get_Char_Index(face, cp);
            }
        }
        if (gid == 0) return null;
        const bm = (try sf.rasterizeFaceGlyph(face, gid, cells, color_emoji)) orelse return null;
        if (sf.max_cached_glyphs > 0) {
            if (cp < 128 and cells == 1 and !color_emoji) {
                if (sf.cache.gpa.dupe(u8, bm.data)) |owned| {
                    sf.ascii_bitmaps[sidx][cp] = .{
                        .x = bm.x,
                        .y = bm.y,
                        .w = bm.w,
                        .h = bm.h,
                        .color = bm.color,
                        .data = owned,
                    };
                } else |_| {}
            } else if (sf.bitmaps.count() < sf.max_cached_glyphs) {
                if (sf.cache.gpa.dupe(u8, bm.data)) |owned| {
                    sf.bitmaps.put(sf.cache.gpa, key, .{
                        .x = bm.x,
                        .y = bm.y,
                        .w = bm.w,
                        .h = bm.h,
                        .color = bm.color,
                        .data = owned,
                    }) catch sf.cache.gpa.free(owned);
                } else |_| {}
            }
        }
        return bm;
    }

    pub fn rasterizeGlyphId(sf: *SharedFont, gid: u32, style: Style, cells: u32, color_emoji: bool) !?Bitmap {
        const face = sf.ensureStyleFace(style);
        if (face == null or gid == 0) return null;
        return sf.rasterizeFaceGlyph(face, gid, cells, color_emoji);
    }

    pub fn shapeRun(
        sf: *SharedFont,
        cps: []const u21,
        style: Style,
        col_offset: usize,
        ligatures: bool,
        out: *std.ArrayList(render.ShapedGlyph),
    ) !bool {
        if (!ligatures or cps.len < 2) return false;
        const sidx = @backingInt(style);
        const face = sf.ensureStyleFace(style);
        const hf = sf.hb_fonts[sidx] orelse return false;
        const buf = sf.hb_buf orelse return false;

        c.hb_buffer_clear_contents(buf);
        c.hb_buffer_set_direction(buf, c.HB_DIRECTION_LTR);
        c.hb_buffer_set_script(buf, c.HB_SCRIPT_LATIN);
        c.hb_buffer_set_language(buf, c.hb_language_from_string("en", 2));
        for (cps, 0..) |cp, i| {
            c.hb_buffer_add(buf, @intCast(cp), @intCast(i));
        }
        const feats = [_]c.hb_feature_t{
            .{ .tag = c.HB_TAG('l', 'i', 'g', 'a'), .value = 1, .start = 0, .end = std.math.maxInt(c_uint) },
            .{ .tag = c.HB_TAG('c', 'a', 'l', 't'), .value = 1, .start = 0, .end = std.math.maxInt(c_uint) },
            .{ .tag = c.HB_TAG('c', 'l', 'i', 'g'), .value = 1, .start = 0, .end = std.math.maxInt(c_uint) },
        };
        c.hb_shape(hf, buf, &feats, feats.len);

        var count: c_uint = 0;
        const infos = c.hb_buffer_get_glyph_infos(buf, &count);
        const pos = c.hb_buffer_get_glyph_positions(buf, &count);
        if (count == 0 or infos == null or pos == null) return false;

        // Only use shaped output if HarfBuzz actually formed a ligature or non-zero offset.
        var shaped = count != cps.len;
        if (!shaped) {
            for (0..count) |i| {
                const raw_gid = c.FT_Get_Char_Index(face, cps[i]);
                if (infos[i].codepoint != raw_gid or pos[i].x_offset != 0 or pos[i].y_offset != 0) {
                    shaped = true;
                    break;
                }
            }
        }
        if (!shaped) return false;

        const fh = faceHash(face);
        for (0..count) |i| {
            const cl_start: usize = @intCast(infos[i].cluster);
            const cl_end: usize = if (i + 1 < count) @intCast(infos[i + 1].cluster) else cps.len;
            const span: u32 = @intCast(@max(1, cl_end -| cl_start));
            try out.append(sf.cache.gpa, .{
                .gid = infos[i].codepoint,
                .face_hash = fh,
                .col_start = col_offset + cl_start,
                .span = span,
                .x_off = @intCast(@divTrunc(pos[i].x_offset, 64)),
                .y_off = @intCast(-@divTrunc(pos[i].y_offset, 64)),
            });
        }
        return true;
    }
};

/// Converts one row of a FreeType mask to RGB coverage. `src` may have padding at the end.
fn expandMaskRow(dst: []u8, src: []const u8, pixel_mode: anytype, antialias: Antialias) void {
    const w = dst.len / 3;
    switch (pixel_mode) {
        c.FT_PIXEL_MODE_LCD => @memcpy(dst, src[0..dst.len]),
        c.FT_PIXEL_MODE_GRAY => for (0..w) |x| {
            // Some faces ignore the monochrome target and still give a gray mask.
            const v: u8 = if (antialias != .none) src[x] else if (src[x] >= 128) 255 else 0;
            @memset(dst[x * 3 ..][0..3], v);
        },
        // One bit per pixel, the most significant bit first.
        c.FT_PIXEL_MODE_MONO => for (0..w) |x| {
            const on = src[x / 8] & (@as(u8, 0x80) >> @intCast(x % 8)) != 0;
            @memset(dst[x * 3 ..][0..3], if (on) 255 else 0);
        },
        else => @memset(dst, 0),
    }
}

fn envSlice(name: [*:0]const u8) ?[]const u8 {
    const ptr = std.c.getenv(name) orelse return null;
    const s = std.mem.span(ptr);
    return if (s.len > 0) s else null;
}

fn mixStatMtime(h: *std.hash.Wyhash, path_z: [*:0]const u8) void {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path_z, 0, .{ .MTIME = true }, &st)) == .SUCCESS) {
        h.update(std.mem.asBytes(&st.mtime.sec));
        h.update(std.mem.asBytes(&st.mtime.nsec));
    } else {
        h.update(&.{0});
    }
}

fn computeFontConfigFingerprint(out: *[24]u8) []const u8 {
    var h = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
    mixStatMtime(&h, "/etc/fonts/conf.d");
    mixStatMtime(&h, "/etc/fonts/fonts.conf");
    mixStatMtime(&h, "/var/cache/fontconfig");
    var buf: [4096]u8 = undefined;
    if (envSlice("XDG_CONFIG_HOME")) |xc| {
        if (std.fmt.bufPrintSentinel(&buf, "{s}/fontconfig", .{xc}, 0)) |pz| mixStatMtime(&h, pz.ptr) else |_| h.update(&.{0});
    } else if (envSlice("HOME")) |home| {
        if (std.fmt.bufPrintSentinel(&buf, "{s}/.config/fontconfig", .{home}, 0)) |pz| mixStatMtime(&h, pz.ptr) else |_| h.update(&.{0});
    } else {
        h.update(&.{0});
    }
    if (envSlice("XDG_CACHE_HOME")) |xc| {
        if (std.fmt.bufPrintSentinel(&buf, "{s}/fontconfig", .{xc}, 0)) |pz| mixStatMtime(&h, pz.ptr) else |_| h.update(&.{0});
    } else if (envSlice("HOME")) |home| {
        if (std.fmt.bufPrintSentinel(&buf, "{s}/.cache/fontconfig", .{home}, 0)) |pz| mixStatMtime(&h, pz.ptr) else |_| h.update(&.{0});
    } else {
        h.update(&.{0});
    }
    return std.fmt.bufPrint(out, "v1:{x:0>16}", .{h.final()}) catch "v1:0";
}

fn writeAllFd(fd: linux.fd_t, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return false;
                rest = rest[rc..];
            },
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

pub const FontCache = struct {
    gpa: std.mem.Allocator,
    ft: c.FT_Library,
    map: std.HashMapUnmanaged(CacheKey, *SharedFont, CacheKeyCtx, 80) = .empty,
    enabled: bool = true,
    max_idle_fonts: usize = 4,
    max_cached_glyphs: usize = 8192,
    fc_inited: bool = false,
    path_cache_path: ?[:0]u8 = null,
    path_cache_fp: [24]u8 = @splat(0),
    path_cache_fp_len: usize = 0,
    path_cache: std.StringHashMapUnmanaged([:0]u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) !FontCache {
        var cache_path: ?[:0]u8 = null;
        if (!builtin.is_test and
            std.c.getenv("FONTCONFIG_FILE") == null and
            std.c.getenv("FONTCONFIG_PATH") == null and
            std.c.getenv("ZTERM_NO_FONT_CACHE") == null)
        {
            if (envSlice("XDG_CACHE_HOME")) |xc| {
                cache_path = std.fmt.allocPrintSentinel(gpa, "{s}/zterm/font-paths-v1.txt", .{xc}, 0) catch null;
            } else if (envSlice("HOME")) |home| {
                cache_path = std.fmt.allocPrintSentinel(gpa, "{s}/.cache/zterm/font-paths-v1.txt", .{home}, 0) catch null;
            }
        }
        return initWithOwnedCachePath(gpa, cache_path);
    }

    fn initWithOwnedCachePath(gpa: std.mem.Allocator, owned_path: ?[:0]u8) !FontCache {
        errdefer if (owned_path) |p| gpa.free(p);
        var ft: c.FT_Library = null;
        if (c.FT_Init_FreeType(&ft) != 0) return error.FreeTypeInit;
        _ = c.FT_Library_SetLcdFilter(ft, c.FT_LCD_FILTER_DEFAULT);
        var fc: FontCache = .{
            .gpa = gpa,
            .ft = ft,
            .path_cache_path = owned_path,
        };
        const fp = computeFontConfigFingerprint(&fc.path_cache_fp);
        fc.path_cache_fp_len = fp.len;
        fc.loadPathCache();
        return fc;
    }

    fn ensureFontconfig(fc: *FontCache) void {
        if (!fc.fc_inited) {
            _ = c.FcInit();
            fc.fc_inited = true;
        }
    }

    fn pathCacheFp(fc: *const FontCache) []const u8 {
        return fc.path_cache_fp[0..fc.path_cache_fp_len];
    }

    fn loadPathCache(fc: *FontCache) void {
        const path_z = fc.path_cache_path orelse return;
        const rc = linux.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        var buf: [16384]u8 = undefined;
        var len: usize = 0;
        while (len < buf.len) {
            const n = linux.read(fd, buf[len..].ptr, buf.len - len);
            switch (linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) break;
                    len += n;
                },
                .INTR => continue,
                else => return,
            }
        }
        var lines = std.mem.splitScalar(u8, buf[0..len], '\n');
        const first = lines.next() orelse return;
        var expected_buf: [32]u8 = undefined;
        const expected = std.fmt.bufPrint(&expected_buf, "fp={s}", .{fc.pathCacheFp()}) catch return;
        if (!std.mem.eql(u8, first, expected)) return;
        var count: usize = 0;
        while (lines.next()) |line| {
            if (line.len == 0 or count >= 64) continue;
            const sep = std.mem.findScalar(u8, line, '\t') orelse continue;
            const key = line[0..sep];
            const val = line[sep + 1 ..];
            if (key.len == 0 or val.len == 0) continue;
            if (fc.path_cache.getPtr(key)) |existing| {
                const val_z = fc.gpa.dupeSentinel(u8, val, 0) catch continue;
                fc.gpa.free(existing.*);
                existing.* = val_z;
            } else {
                const key_dup = fc.gpa.dupe(u8, key) catch continue;
                const val_z = fc.gpa.dupeSentinel(u8, val, 0) catch {
                    fc.gpa.free(key_dup);
                    continue;
                };
                fc.path_cache.put(fc.gpa, key_dup, val_z) catch {
                    fc.gpa.free(key_dup);
                    fc.gpa.free(val_z);
                    continue;
                };
                count += 1;
            }
        }
    }

    fn savePathCache(fc: *FontCache) void {
        const path_z = fc.path_cache_path orelse return;
        if (std.fs.path.dirname(path_z)) |dir| {
            var dir_buf: [4096]u8 = undefined;
            if (std.fs.path.dirname(dir)) |parent| {
                if (parent.len > 0) {
                    if (std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{parent}, 0)) |pz| {
                        _ = linux.mkdir(pz.ptr, 0o755);
                    } else |_| {}
                }
            }
            if (dir.len > 0) {
                if (std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0)) |dz| {
                    _ = linux.mkdir(dz.ptr, 0o755);
                } else |_| {}
            }
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(fc.gpa);
        out.appendSlice(fc.gpa, "fp=") catch return;
        out.appendSlice(fc.gpa, fc.pathCacheFp()) catch return;
        out.append(fc.gpa, '\n') catch return;
        var it = fc.path_cache.iterator();
        while (it.next()) |e| {
            out.appendSlice(fc.gpa, e.key_ptr.*) catch return;
            out.append(fc.gpa, '\t') catch return;
            out.appendSlice(fc.gpa, e.value_ptr.*) catch return;
            out.append(fc.gpa, '\n') catch return;
        }
        var tmp_buf: [4096]u8 = undefined;
        const tmp_z = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tmp.{d}", .{ path_z, linux.getpid() }, 0) catch return;
        const rc = linux.open(tmp_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
        if (linux.errno(rc) != .SUCCESS) return;
        const fd: linux.fd_t = @intCast(rc);
        const wrote = writeAllFd(fd, out.items);
        _ = linux.close(fd);
        if (!wrote) {
            _ = linux.unlink(tmp_z.ptr);
            return;
        }
        if (linux.errno(linux.rename(tmp_z.ptr, path_z.ptr)) != .SUCCESS) {
            _ = linux.unlink(tmp_z.ptr);
        }
    }

    fn putPathCache(fc: *FontCache, key: []const u8, path: []const u8) void {
        if (fc.path_cache.getPtr(key)) |existing| {
            if (std.mem.eql(u8, existing.*, path)) return;
            const val_z = fc.gpa.dupeSentinel(u8, path, 0) catch return;
            fc.gpa.free(existing.*);
            existing.* = val_z;
        } else {
            if (fc.path_cache.count() >= 64) return;
            const key_dup = fc.gpa.dupe(u8, key) catch return;
            const val_z = fc.gpa.dupeSentinel(u8, path, 0) catch {
                fc.gpa.free(key_dup);
                return;
            };
            fc.path_cache.put(fc.gpa, key_dup, val_z) catch {
                fc.gpa.free(key_dup);
                fc.gpa.free(val_z);
                return;
            };
        }
        fc.savePathCache();
    }

    fn openFaceByStyle(fc: *FontCache, family: [:0]const u8, style: Style) ?c.FT_Face {
        var key_buf: [512]u8 = undefined;
        const key_opt: ?[]const u8 = std.fmt.bufPrint(&key_buf, "{d}:{s}", .{ @backingInt(style), family }) catch null;
        if (key_opt) |key| {
            if (fc.path_cache.get(key)) |cached_path| {
                var face: c.FT_Face = null;
                if (c.FT_New_Face(fc.ft, cached_path.ptr, 0, &face) == 0) return face;
            }
        }
        fc.ensureFontconfig();
        const path = SharedFont.matchFont(fc.gpa, family, style, null, false) catch return null;
        defer fc.gpa.free(path);
        var face: c.FT_Face = null;
        if (c.FT_New_Face(fc.ft, path.ptr, 0, &face) != 0) return null;
        if (key_opt) |key| fc.putPathCache(key, path);
        return face;
    }

    pub fn deinit(fc: *FontCache) void {
        var it = fc.map.valueIterator();
        while (it.next()) |sf| sf.*.deinit();
        fc.map.deinit(fc.gpa);
        var pit = fc.path_cache.iterator();
        while (pit.next()) |e| {
            fc.gpa.free(e.key_ptr.*);
            fc.gpa.free(e.value_ptr.*);
        }
        fc.path_cache.deinit(fc.gpa);
        if (fc.path_cache_path) |p| fc.gpa.free(p);
        _ = c.FT_Done_FreeType(fc.ft);
    }

    pub fn acquire(fc: *FontCache, family: []const u8, pixel_size: f32) !*SharedFont {
        return fc.acquireSpec(.{ .normal = family }, pixel_size);
    }

    pub fn acquireSpec(fc: *FontCache, spec: FontSpec, pixel_size: f32) !*SharedFont {
        const px = @max(6.0, pixel_size);
        const px_i32: i32 = @intFromFloat(@round(px * 4.0));
        const thickness_26_6: i32 = @intFromFloat(@round(std.math.clamp(spec.thickness, -1.0, 2.0) * 64.0));
        const lookup: CacheKey = .{
            .family = @constCast(spec.normal),
            .bold = spec.bold orelse "",
            .italic = spec.italic orelse "",
            .bold_italic = spec.bold_italic orelse "",
            .offset_x = spec.offset_x,
            .offset_y = spec.offset_y,
            .px_i32 = px_i32,
            .antialias = spec.antialias,
            .hinting = spec.hinting,
            .thickness_26_6 = thickness_26_6,
        };
        if (fc.map.get(lookup)) |sf| {
            sf.refcount += 1;
            return sf;
        }

        const fam_z = try fc.gpa.dupeSentinel(u8, spec.normal, 0);
        errdefer fc.gpa.free(fam_z);

        var style_fams: [4]?[:0]u8 = @splat(null);
        errdefer for (style_fams) |ms| if (ms) |s| fc.gpa.free(s);
        if (spec.bold) |b| if (b.len > 0) {
            style_fams[@backingInt(Style.bold)] = try fc.gpa.dupeSentinel(u8, b, 0);
        };
        if (spec.italic) |it_f| if (it_f.len > 0) {
            style_fams[@backingInt(Style.italic)] = try fc.gpa.dupeSentinel(u8, it_f, 0);
        };
        if (spec.bold_italic) |bi| if (bi.len > 0) {
            style_fams[@backingInt(Style.bold_italic)] = try fc.gpa.dupeSentinel(u8, bi, 0);
        };

        var faces: [4]c.FT_Face = @splat(null);
        var hb_fonts: [4]?*c.hb_font_t = @splat(null);
        // Load only Regular face eagerly; Bold/Italic/BoldItalic load lazily on first use (cuts startup FcFontMatch by 75%).
        if (fc.openFaceByStyle(fam_z, .regular)) |face| {
            SharedFont.loadFaceSize(face, px);
            faces[0] = face;
            hb_fonts[0] = c.hb_ft_font_create_referenced(face);
        }
        if (faces[0] == null) return error.NoFont;

        const base = faces[0].*.size.*.metrics;
        const ascent: i32 = @intCast(@max(1, @divTrunc(base.ascender + 32, 64)));
        const descent: i32 = @intCast(@max(1, @divTrunc(-base.descender + 32, 64)));
        const base_ch: i32 = @intCast(@max(ascent + descent, @divTrunc(base.height + 32, 64)));
        const cell_h: u32 = @intCast(@max(1, base_ch + spec.offset_y));

        var base_cw: i32 = @max(1, @as(i32, @intFromFloat(@round(px * 0.6))));
        if (c.FT_Load_Char(faces[0], 'M', c.FT_LOAD_DEFAULT) == 0) {
            const adv = @divTrunc(faces[0].*.glyph.*.advance.x + 32, 64);
            if (adv > 0) base_cw = @intCast(adv);
        }
        const cell_w: u32 = @intCast(@max(1, base_cw + spec.offset_x));
        const line_h: u32 = @max(1, cell_h / 16);
        const baseline: i32 = @max(1, ascent + @divTrunc(spec.offset_y, 2));

        const sf = try fc.gpa.create(SharedFont);
        sf.* = .{
            .cache = fc,
            .family = fam_z,
            .style_families = style_fams,
            .offset_x = spec.offset_x,
            .offset_y = spec.offset_y,
            .px_i32 = px_i32,
            .antialias = spec.antialias,
            .hinting = spec.hinting,
            .thickness_26_6 = thickness_26_6,
            .pixel_size = px,
            .faces = faces,
            .hb_fonts = hb_fonts,
            .hb_buf = c.hb_buffer_create(),
            .cell_w = cell_w,
            .cell_h = cell_h,
            .baseline = baseline,
            .underline_y = @min(@as(i32, @intCast(cell_h -| line_h)), baseline + @max(1, @divTrunc(descent, 2))),
            .strike_y = @divTrunc(baseline * 2, 3),
            .line_h = line_h,
            .max_cached_glyphs = if (fc.enabled) fc.max_cached_glyphs else 0,
        };
        const key: CacheKey = .{
            .family = fam_z,
            .bold = if (style_fams[@backingInt(Style.bold)]) |s| s else "",
            .italic = if (style_fams[@backingInt(Style.italic)]) |s| s else "",
            .bold_italic = if (style_fams[@backingInt(Style.bold_italic)]) |s| s else "",
            .offset_x = spec.offset_x,
            .offset_y = spec.offset_y,
            .px_i32 = px_i32,
            .antialias = spec.antialias,
            .hinting = spec.hinting,
            .thickness_26_6 = thickness_26_6,
        };
        try fc.map.put(fc.gpa, key, sf);
        return sf;
    }

    pub fn release(fc: *FontCache, sf: *SharedFont) void {
        if (sf.refcount > 1) {
            sf.refcount -= 1;
            return;
        }
        // Keep up to 4 idle cached sizes warm in --server so subsequent windows open fast.
        sf.refcount = 0;
        var idle: usize = 0;
        var it = fc.map.valueIterator();
        while (it.next()) |v| {
            if (v.*.refcount == 0) idle += 1;
        }
        if (!fc.enabled or idle > fc.max_idle_fonts) {
            const key: CacheKey = .{
                .family = sf.family,
                .bold = if (sf.style_families[@backingInt(Style.bold)]) |s| s else "",
                .italic = if (sf.style_families[@backingInt(Style.italic)]) |s| s else "",
                .bold_italic = if (sf.style_families[@backingInt(Style.bold_italic)]) |s| s else "",
                .offset_x = sf.offset_x,
                .offset_y = sf.offset_y,
                .px_i32 = sf.px_i32,
                .antialias = sf.antialias,
                .hinting = sf.hinting,
                .thickness_26_6 = sf.thickness_26_6,
            };
            _ = fc.map.remove(key);
            sf.deinit();
        }
    }
};

/// Lightweight per-window handle pointing into the shared `FontCache`.
pub const Font = struct {
    cache: *FontCache,
    shared: *SharedFont,
    ligatures: bool = true,
    color_emoji: bool = true,
    cell_w: u32,
    cell_h: u32,
    baseline: i32,
    underline_y: i32,
    strike_y: i32,
    line_h: u32,

    pub fn acquire(cache: *FontCache, family: []const u8, pixel_size: f32, ligatures: bool) !Font {
        return acquireEx(cache, family, pixel_size, ligatures, true);
    }

    pub fn acquireEx(cache: *FontCache, family: []const u8, pixel_size: f32, ligatures: bool, color_emoji: bool) !Font {
        return acquireSpec(cache, .{ .normal = family }, pixel_size, ligatures, color_emoji);
    }

    pub fn acquireSpec(cache: *FontCache, spec: FontSpec, pixel_size: f32, ligatures: bool, color_emoji: bool) !Font {
        const sf = try cache.acquireSpec(spec, pixel_size);
        return .{
            .cache = cache,
            .shared = sf,
            .ligatures = ligatures,
            .color_emoji = color_emoji,
            .cell_w = sf.cell_w,
            .cell_h = sf.cell_h,
            .baseline = sf.baseline,
            .underline_y = sf.underline_y,
            .strike_y = sf.strike_y,
            .line_h = sf.line_h,
        };
    }

    pub fn deinit(f: *Font) void {
        f.cache.release(f.shared);
    }

    pub fn ligaturesEnabled(f: *const Font) bool {
        return f.ligatures;
    }

    pub fn rasterize(f: *Font, cp: u21, style: Style, cells: u32) !?Bitmap {
        return f.shared.rasterize(cp, style, cells, f.color_emoji);
    }

    pub fn rasterizeGlyphId(f: *Font, gid: u32, style: Style, cells: u32) !?Bitmap {
        return f.shared.rasterizeGlyphId(gid, style, cells, f.color_emoji);
    }

    pub fn shapeRun(f: *Font, cps: []const u21, style: Style, col_offset: usize, out: *std.ArrayList(render.ShapedGlyph)) !bool {
        return f.shared.shapeRun(cps, style, col_offset, f.ligatures, out);
    }
};

/// Returns true for Unicode emoji codepoints that should prefer a color emoji font.
pub fn isEmojiPresentation(cp: u21) bool {
    if (cp >= 0x1f000 and cp <= 0x1faff) return true;
    return switch (cp) {
        0x231a...0x231b,
        0x23e9...0x23ec,
        0x23f0,
        0x23f3,
        0x25fd...0x25fe,
        0x2614...0x2615,
        0x2648...0x2653,
        0x267f,
        0x2693,
        0x26a1,
        0x26aa...0x26ab,
        0x26bd...0x26be,
        0x26c4...0x26c5,
        0x26ce,
        0x26d4,
        0x26ea,
        0x26f2...0x26f3,
        0x26f5,
        0x26fa,
        0x26fd,
        0x2705,
        0x270a...0x270b,
        0x2728,
        0x274c,
        0x274e,
        0x2753...0x2755,
        0x2757,
        0x2795...0x2797,
        0x27b0,
        0x27bf,
        0x2b1b...0x2b1c,
        0x2b50,
        0x2b55,
        => true,
        else => false,
    };
}

test "isEmojiPresentation distinguishes emoji from text and box drawing" {
    try std.testing.expect(isEmojiPresentation(0x1f600)); // 😀
    try std.testing.expect(isEmojiPresentation(0x26a1)); // ⚡
    try std.testing.expect(isEmojiPresentation(0x2705)); // ✅
    try std.testing.expect(!isEmojiPresentation('A'));
    try std.testing.expect(!isEmojiPresentation('Ж'));
    try std.testing.expect(!isEmojiPresentation(0x2500)); // ─
    try std.testing.expect(!isEmojiPresentation(0x2192)); // →
    try std.testing.expect(!isEmojiPresentation('世'));
}

test "color emoji rasterize from color font when installed" {
    const gpa = std.testing.allocator;
    var fc = try FontCache.init(gpa);
    defer fc.deinit();

    var font = try Font.acquireEx(&fc, "monospace", 16.0, true, true);
    defer font.deinit();

    const a_bm = (try font.rasterize('A', .regular, 1)).?;
    try std.testing.expect(!a_bm.color);
    if (try font.rasterize(0x2500, .regular, 1)) |box_bm| {
        try std.testing.expect(!box_bm.color);
    }

    if (font.shared.colorEmojiFace(0x1f600) != null) {
        for ([_]u21{ 0x1f600, 0x26a1, 0x2705 }) |cp| {
            const bm = (try font.rasterize(cp, .regular, 2)).?;
            try std.testing.expect(bm.color);
            try std.testing.expect(bm.w > 0 and bm.h > 0);
        }

        var mono_font = try Font.acquireEx(&fc, "monospace", 16.0, true, false);
        defer mono_font.deinit();
        if (try mono_font.rasterize(0x1f600, .regular, 2)) |mbm| {
            try std.testing.expect(!mbm.color);
        }
    }
}

test "FontSpec applies bold/italic overrides and cell offset cleanly" {
    const gpa = std.testing.allocator;
    var fc = try FontCache.init(gpa);
    defer fc.deinit();

    var base = try Font.acquireSpec(&fc, .{ .normal = "monospace" }, 16.0, true, true);
    defer base.deinit();

    var off = try Font.acquireSpec(&fc, .{
        .normal = "monospace",
        .bold = "sans-serif",
        .italic = "serif",
        .bold_italic = "monospace",
        .offset_x = 2,
        .offset_y = 4,
    }, 16.0, true, true);
    defer off.deinit();

    try std.testing.expectEqual(base.cell_w + 2, off.cell_w);
    try std.testing.expectEqual(base.cell_h + 4, off.cell_h);
    try std.testing.expectEqual(base.baseline + 2, off.baseline);
    try std.testing.expect((try off.rasterize('B', .bold, 1)) != null);
    try std.testing.expect((try off.rasterize('I', .italic, 1)) != null);
}

test "expandMaskRow unpacks monochrome rows with padding and thresholds gray" {
    // 9 pixels: 1010 0101 1, then unused bits and padding bytes that must be ignored.
    const mono = [_]u8{ 0b1010_0101, 0b1111_1111, 0xff, 0xff };
    var row: [9 * 3]u8 = undefined;
    expandMaskRow(&row, &mono, c.FT_PIXEL_MODE_MONO, .none);
    for ([_]u8{ 1, 0, 1, 0, 0, 1, 0, 1, 1 }, 0..) |on, x| {
        for (row[x * 3 ..][0..3]) |v| try std.testing.expectEqual(on * 255, v);
    }
    expandMaskRow(&row, &.{ 0, 0b0111_1111, 0xff, 0xff }, c.FT_PIXEL_MODE_MONO, .none);
    for (row) |v| try std.testing.expectEqual(0, v);

    var gray: [4 * 3]u8 = undefined;
    const levels = [_]u8{ 0, 127, 128, 255, 99 };
    expandMaskRow(&gray, &levels, c.FT_PIXEL_MODE_GRAY, .none);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 255, 255, 255, 255, 255, 255 }, &gray);
    expandMaskRow(&gray, &levels, c.FT_PIXEL_MODE_GRAY, .grayscale);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 127, 127, 127, 128, 128, 128, 255, 255, 255 }, &gray);
}

test "antialias modes: masks for every style, Cyrillic and fallback fonts" {
    const gpa = std.testing.allocator;
    var fc = try FontCache.init(gpa);
    defer fc.deinit();

    var cell: ?[2]u32 = null;
    for ([_]Antialias{ .lcd, .grayscale, .none }) |mode| {
        var font = try Font.acquireSpec(&fc, .{ .normal = "monospace", .antialias = mode }, 18.33, true, true);
        defer font.deinit();
        // The mode must not change the layout.
        if (cell) |k| try std.testing.expectEqual(k, .{ font.cell_w, font.cell_h }) else cell = .{ font.cell_w, font.cell_h };

        var partial = false;
        var visible = false;
        for ([_]Style{ .regular, .bold, .italic, .bold_italic }) |style| {
            for ([_]u21{ 'S', 'W', '/', 'ж', 'Ї', '世' }) |cp| {
                const bm = (try font.rasterize(cp, style, 1)) orelse continue;
                if (bm.color) continue;
                try std.testing.expectEqual(bm.w * bm.h * 3, bm.data.len);
                var i: usize = 0;
                while (i < bm.data.len) : (i += 3) {
                    const px = bm.data[i..][0..3];
                    if (mode != .lcd) try std.testing.expect(px[0] == px[1] and px[1] == px[2]);
                    if (px[1] != 0) visible = true;
                    if (px[1] != 0 and px[1] != 255) partial = true;
                }
            }
        }
        try std.testing.expect(visible);
        try std.testing.expectEqual(mode != .none, partial);

        // Colour emoji do not depend on the mode.
        if (font.shared.colorEmojiFace(0x1f600) != null) {
            try std.testing.expect((try font.rasterize(0x1f600, .regular, 2)).?.color);
        }
    }
}

test "font cache reuses a mode and keeps modes apart" {
    const gpa = std.testing.allocator;
    var fc = try FontCache.init(gpa);
    defer fc.deinit();
    fc.max_idle_fonts = 0;

    const spec: FontSpec = .{ .normal = "monospace", .antialias = .grayscale };
    const gray = try fc.acquireSpec(spec, 16.0);
    try std.testing.expectEqual(gray, try fc.acquireSpec(spec, 16.0));
    const lcd = try fc.acquireSpec(.{ .normal = "monospace", .antialias = .lcd }, 16.0);
    const none = try fc.acquireSpec(.{ .normal = "monospace", .antialias = .none }, 16.0);
    try std.testing.expect(gray != lcd and gray != none and lcd != none);
    try std.testing.expectEqual(3, fc.map.count());

    // Eviction removes exactly the entry of the released mode.
    fc.release(gray);
    try std.testing.expectEqual(3, fc.map.count());
    fc.release(gray);
    try std.testing.expectEqual(2, fc.map.count());
    try std.testing.expectEqual(lcd, try fc.acquireSpec(.{ .normal = "monospace", .antialias = .lcd }, 16.0));
    fc.release(lcd);
    fc.release(lcd);
    fc.release(none);
    try std.testing.expectEqual(0, fc.map.count());
}

test "hinting modes across all antialias modes and stroke thickness monotonicity" {
    const gpa = std.testing.allocator;
    var fc = try FontCache.init(gpa);
    defer fc.deinit();

    const samples = [_]u21{ 'H', 'S', 'e', 'W', 'ж', 'Ї' };

    // Hinting x Antialias matrix
    for ([_]Antialias{ .lcd, .grayscale, .none }) |aa| {
        var masks_none: [samples.len]usize = @splat(0);
        var masks_full: [samples.len]usize = @splat(0);
        var hash_none = std.hash.Wyhash.init(1);
        var hash_full = std.hash.Wyhash.init(1);

        for ([_]Hinting{ .none, .slight, .medium, .full }) |h| {
            var font = try Font.acquireSpec(&fc, .{ .normal = "monospace", .antialias = aa, .hinting = h }, 16.0, true, true);
            defer font.deinit();
            for (samples, 0..) |cp, si| {
                const bm = (try font.rasterize(cp, .regular, 1)) orelse continue;
                try std.testing.expect(!bm.color);
                try std.testing.expectEqual(bm.w * bm.h * 3, bm.data.len);
                var i: usize = 0;
                while (i < bm.data.len) : (i += 3) {
                    const px = bm.data[i..][0..3];
                    if (aa == .none) {
                        for (px) |v| try std.testing.expect(v == 0 or v == 255);
                    } else if (aa == .grayscale) {
                        try std.testing.expect(px[0] == px[1] and px[1] == px[2]);
                    }
                }
                if (h == .none) {
                    masks_none[si] = bm.data.len;
                    hash_none.update(bm.data);
                } else if (h == .full) {
                    masks_full[si] = bm.data.len;
                    hash_full.update(bm.data);
                }
            }
            if (font.shared.colorEmojiFace(0x1f600) != null) {
                try std.testing.expect((try font.rasterize(0x1f600, .regular, 2)).?.color);
            }
        }
        try std.testing.expect(hash_none.final() != hash_full.final() or !std.mem.eql(usize, &masks_none, &masks_full));
    }

    // Stroke thickness monotonicity across antialias modes
    const thicknesses = [_]f32{ -0.25, 0.0, 0.5, 1.0 };
    for ([_]Antialias{ .lcd, .grayscale, .none }) |aa| {
        var totals: [thicknesses.len]u64 = @splat(0);
        for (thicknesses, 0..) |th, ti| {
            var font = try Font.acquireSpec(&fc, .{ .normal = "monospace", .antialias = aa, .hinting = .slight, .thickness = th }, 20.0, true, true);
            defer font.deinit();
            for (samples) |cp| {
                const bm = (try font.rasterize(cp, .regular, 1)) orelse continue;
                for (bm.data) |v| totals[ti] += v;
            }
        }
        try std.testing.expect(totals[0] < totals[1]);
        try std.testing.expect(totals[1] < totals[2]);
        try std.testing.expect(totals[2] < totals[3]);
    }
}

test "font cache separates hinting and thickness keys and evicts cleanly" {
    const gpa = std.testing.allocator;
    var fc = try FontCache.init(gpa);
    defer fc.deinit();
    fc.max_idle_fonts = 0;

    const a = try fc.acquireSpec(.{ .normal = "monospace", .hinting = .none, .thickness = 0.0 }, 16.0);
    const b = try fc.acquireSpec(.{ .normal = "monospace", .hinting = .full, .thickness = 0.0 }, 16.0);
    const d = try fc.acquireSpec(.{ .normal = "monospace", .hinting = .full, .thickness = 0.5 }, 16.0);
    const d2 = try fc.acquireSpec(.{ .normal = "monospace", .hinting = .full, .thickness = 0.5 }, 16.0);
    try std.testing.expect(a != b and b != d and a != d);
    try std.testing.expectEqual(d, d2);
    try std.testing.expectEqual(@as(usize, 3), fc.map.count());

    fc.release(d2);
    try std.testing.expectEqual(@as(usize, 3), fc.map.count());
    fc.release(d);
    try std.testing.expectEqual(@as(usize, 2), fc.map.count());
    fc.release(b);
    fc.release(a);
    try std.testing.expectEqual(@as(usize, 0), fc.map.count());
}

test "font path cache avoids FcInit on hit and falls back on mismatch or missing file" {
    const gpa = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const tmp_path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/zterm-font-cache-test-{d}.txt", .{linux.getpid()}, 0);
    defer _ = linux.unlink(tmp_path.ptr);

    // 1. Cold cache initializes fontconfig and saves resolved path to disk.
    {
        const p1 = try gpa.dupeSentinel(u8, tmp_path, 0);
        var fc = try FontCache.initWithOwnedCachePath(gpa, p1);
        defer fc.deinit();
        try std.testing.expect(!fc.fc_inited);
        const sf = try fc.acquireSpec(.{ .normal = "monospace" }, 16.0);
        defer fc.release(sf);
        try std.testing.expect(fc.fc_inited);
        try std.testing.expect(fc.path_cache.get("0:monospace") != null);
    }

    // 2. Warm cache hit loads FreeType face directly without calling FcInit.
    {
        const p2 = try gpa.dupeSentinel(u8, tmp_path, 0);
        var fc = try FontCache.initWithOwnedCachePath(gpa, p2);
        defer fc.deinit();
        const sf = try fc.acquireSpec(.{ .normal = "monospace" }, 16.0);
        defer fc.release(sf);
        try std.testing.expect(!fc.fc_inited);
    }

    // 3. Mismatched fingerprint invalidates cache and falls back cleanly.
    {
        const rc = linux.open(tmp_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const fd: linux.fd_t = @intCast(rc);
        _ = writeAllFd(fd, "fp=v0:deadbeefdeadbeef\n0:monospace\t/no/such/font.ttf\n");
        _ = linux.close(fd);

        const p3 = try gpa.dupeSentinel(u8, tmp_path, 0);
        var fc = try FontCache.initWithOwnedCachePath(gpa, p3);
        defer fc.deinit();
        try std.testing.expect(fc.path_cache.get("0:monospace") == null);
        const sf = try fc.acquireSpec(.{ .normal = "monospace" }, 16.0);
        defer fc.release(sf);
        try std.testing.expect(fc.fc_inited);
    }

    // 4. Valid fingerprint pointing to missing font file falls back cleanly and refreshes cache.
    {
        var fp_buf: [24]u8 = undefined;
        const fp = computeFontConfigFingerprint(&fp_buf);
        var body_buf: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "fp={s}\n0:monospace\t/tmp/definitely-missing-zterm-font.ttf\n", .{fp});
        const rc = linux.open(tmp_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const fd: linux.fd_t = @intCast(rc);
        _ = writeAllFd(fd, body);
        _ = linux.close(fd);

        const p4 = try gpa.dupeSentinel(u8, tmp_path, 0);
        var fc = try FontCache.initWithOwnedCachePath(gpa, p4);
        defer fc.deinit();
        const sf = try fc.acquireSpec(.{ .normal = "monospace" }, 16.0);
        defer fc.release(sf);
        try std.testing.expect(fc.fc_inited);
        const refreshed = fc.path_cache.get("0:monospace").?;
        try std.testing.expect(!std.mem.eql(u8, refreshed, "/tmp/definitely-missing-zterm-font.ttf"));
    }
}
