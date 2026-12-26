//! Shared FreeType + fontconfig + HarfBuzz font cache with LCD subpixel glyphs,
//! BGRA color emoji (`FT_LOAD_COLOR`), and fast ligature shaping.
const std = @import("std");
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

const CacheKey = struct {
    family: []u8,
    px_i32: i32,
};

const CacheKeyCtx = struct {
    pub fn hash(_: CacheKeyCtx, k: CacheKey) u64 {
        var h = std.hash.Wyhash.init(0x517cc1b727220a95);
        h.update(k.family);
        h.update(std.mem.asBytes(&k.px_i32));
        return h.final();
    }
    pub fn eql(_: CacheKeyCtx, a: CacheKey, b: CacheKey) bool {
        return a.px_i32 == b.px_i32 and std.mem.eql(u8, a.family, b.family);
    }
};

pub const SharedFont = struct {
    cache: *FontCache,
    family: [:0]u8,
    px_i32: i32,
    pixel_size: f32,
    faces: [4]c.FT_Face,
    hb_fonts: [4]?*c.hb_font_t = @splat(null),
    hb_buf: ?*c.hb_buffer_t = null,
    fallbacks: std.StringHashMapUnmanaged(c.FT_Face) = .empty,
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
            gpa.free(e.key_ptr.*);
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

    fn matchFont(gpa: std.mem.Allocator, family: [:0]const u8, style: Style, cp: ?u21) ![:0]u8 {
        const pat = c.FcPatternCreate() orelse return error.FontConfig;
        defer c.FcPatternDestroy(pat);
        _ = c.FcPatternAddString(pat, c.FC_FAMILY, @ptrCast(family.ptr));
        const weight: c_int = if (style == .bold or style == .bold_italic) c.FC_WEIGHT_BOLD else c.FC_WEIGHT_REGULAR;
        const slant: c_int = if (style == .italic or style == .bold_italic) c.FC_SLANT_ITALIC else c.FC_SLANT_ROMAN;
        _ = c.FcPatternAddInteger(pat, c.FC_WEIGHT, weight);
        _ = c.FcPatternAddInteger(pat, c.FC_SLANT, slant);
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

    fn fallbackFace(sf: *SharedFont, cp: u21, style: Style) ?c.FT_Face {
        const gpa = sf.cache.gpa;
        const path = matchFont(gpa, sf.family, style, cp) catch return null;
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

    fn rasterizeFaceGlyph(sf: *SharedFont, face: c.FT_Face, gid: u32, cells: u32, color_emoji: bool) !?Bitmap {
        const gpa = sf.cache.gpa;
        const has_color = color_emoji and (face.*.face_flags & c.FT_FACE_FLAG_COLOR) != 0;
        const flags: c.FT_Int32 = if (has_color)
            c.FT_LOAD_COLOR | c.FT_LOAD_RENDER
        else
            c.FT_LOAD_RENDER | c.FT_LOAD_TARGET_LCD;

        if (c.FT_Load_Glyph(face, gid, flags) != 0) {
            if (c.FT_Load_Glyph(face, gid, c.FT_LOAD_RENDER) != 0) return null;
        }
        const slot = face.*.glyph;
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
                    const di = (dy * dst_w + dx) * 4;
                    sf.scratch.items[di] = @intCast(sr / cnt);
                    sf.scratch.items[di + 1] = @intCast(sg / cnt);
                    sf.scratch.items[di + 2] = @intCast(sb / cnt);
                    sf.scratch.items[di + 3] = @intCast(sa / cnt);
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
            if (is_lcd) {
                @memcpy(dst_row, src_row[0 .. w * 3]);
            } else if (bm.pixel_mode == c.FT_PIXEL_MODE_GRAY) {
                for (0..w) |x| {
                    const v = src_row[x];
                    dst_row[x * 3] = v;
                    dst_row[x * 3 + 1] = v;
                    dst_row[x * 3 + 2] = v;
                }
            } else {
                @memset(dst_row, 0);
            }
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
        const path = SharedFont.matchFont(sf.cache.gpa, sf.family, style, null) catch null;
        if (path) |p| {
            defer sf.cache.gpa.free(p);
            var face: c.FT_Face = null;
            if (c.FT_New_Face(sf.cache.ft, p.ptr, 0, &face) == 0) {
                SharedFont.loadFaceSize(face, sf.pixel_size);
                sf.faces[i] = face;
                sf.hb_fonts[i] = c.hb_ft_font_create_referenced(face);
                return face;
            }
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
        var face = sf.ensureStyleFace(style);
        var gid = c.FT_Get_Char_Index(face, cp);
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

pub const FontCache = struct {
    gpa: std.mem.Allocator,
    ft: c.FT_Library,
    map: std.HashMapUnmanaged(CacheKey, *SharedFont, CacheKeyCtx, 80) = .empty,
    enabled: bool = true,
    max_idle_fonts: usize = 4,
    max_cached_glyphs: usize = 8192,

    pub fn init(gpa: std.mem.Allocator) !FontCache {
        var ft: c.FT_Library = null;
        if (c.FT_Init_FreeType(&ft) != 0) return error.FreeTypeInit;
        _ = c.FT_Library_SetLcdFilter(ft, c.FT_LCD_FILTER_DEFAULT);
        _ = c.FcInit();
        return .{ .gpa = gpa, .ft = ft };
    }

    pub fn deinit(fc: *FontCache) void {
        var it = fc.map.valueIterator();
        while (it.next()) |sf| sf.*.deinit();
        fc.map.deinit(fc.gpa);
        _ = c.FT_Done_FreeType(fc.ft);
    }

    pub fn acquire(fc: *FontCache, family: []const u8, pixel_size: f32) !*SharedFont {
        const px = @max(6.0, pixel_size);
        const px_i32: i32 = @intFromFloat(@round(px * 4.0));
        const lookup: CacheKey = .{ .family = @constCast(family), .px_i32 = px_i32 };
        if (fc.map.get(lookup)) |sf| {
            sf.refcount += 1;
            return sf;
        }

        const fam_z = try fc.gpa.dupeSentinel(u8, family, 0);
        errdefer fc.gpa.free(fam_z);

        var faces: [4]c.FT_Face = @splat(null);
        var hb_fonts: [4]?*c.hb_font_t = @splat(null);
        // Load only Regular face eagerly; Bold/Italic/BoldItalic load lazily on first use (cuts startup FcFontMatch by 75%).
        const path0 = SharedFont.matchFont(fc.gpa, fam_z, .regular, null) catch null;
        if (path0) |p| {
            defer fc.gpa.free(p);
            var face: c.FT_Face = null;
            if (c.FT_New_Face(fc.ft, p.ptr, 0, &face) == 0) {
                SharedFont.loadFaceSize(face, px);
                faces[0] = face;
                hb_fonts[0] = c.hb_ft_font_create_referenced(face);
            }
        }
        if (faces[0] == null) return error.NoFont;

        const base = faces[0].*.size.*.metrics;
        const ascent: i32 = @intCast(@max(1, @divTrunc(base.ascender + 32, 64)));
        const descent: i32 = @intCast(@max(1, @divTrunc(-base.descender + 32, 64)));
        const cell_h: u32 = @intCast(@max(ascent + descent, @divTrunc(base.height + 32, 64)));

        var cell_w: u32 = @max(1, @as(u32, @intFromFloat(@round(px * 0.6))));
        if (c.FT_Load_Char(faces[0], 'M', c.FT_LOAD_DEFAULT) == 0) {
            const adv = @divTrunc(faces[0].*.glyph.*.advance.x + 32, 64);
            if (adv > 0) cell_w = @intCast(adv);
        }
        const line_h: u32 = @max(1, cell_h / 16);

        const sf = try fc.gpa.create(SharedFont);
        sf.* = .{
            .cache = fc,
            .family = fam_z,
            .px_i32 = px_i32,
            .pixel_size = px,
            .faces = faces,
            .hb_fonts = hb_fonts,
            .hb_buf = c.hb_buffer_create(),
            .cell_w = cell_w,
            .cell_h = cell_h,
            .baseline = ascent,
            .underline_y = @min(@as(i32, @intCast(cell_h -| line_h)), ascent + @max(1, @divTrunc(descent, 2))),
            .strike_y = @divTrunc(ascent * 2, 3),
            .line_h = line_h,
            .max_cached_glyphs = if (fc.enabled) fc.max_cached_glyphs else 0,
        };
        try fc.map.put(fc.gpa, .{ .family = fam_z, .px_i32 = px_i32 }, sf);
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
            const key: CacheKey = .{ .family = sf.family, .px_i32 = sf.px_i32 };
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
        const sf = try cache.acquire(family, pixel_size);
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
