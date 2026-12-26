//! FreeType + fontconfig font loader with LCD subpixel coverage and fallback cache.
const std = @import("std");
const c = @import("c");
const render = @import("render");

pub const Style = render.FontStyle;
pub const Bitmap = render.Bitmap;

pub const Font = struct {
    gpa: std.mem.Allocator,
    ft: c.FT_Library,
    faces: [4]c.FT_Face,
    fallbacks: std.StringHashMapUnmanaged(c.FT_Face) = .empty,
    family: [:0]u8,
    pixel_size: f32,
    cell_w: u32,
    cell_h: u32,
    baseline: i32,
    underline_y: i32,
    strike_y: i32,
    line_h: u32,
    scratch: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, family: []const u8, pixel_size: f32) !Font {
        var ft: c.FT_Library = null;
        if (c.FT_Init_FreeType(&ft) != 0) return error.FreeTypeInit;
        errdefer _ = c.FT_Done_FreeType(ft);
        _ = c.FT_Library_SetLcdFilter(ft, c.FT_LCD_FILTER_DEFAULT);

        _ = c.FcInit();
        const fam_z = try gpa.dupeSentinel(u8, family, 0);
        errdefer gpa.free(fam_z);

        const px = @max(6.0, pixel_size);
        var faces: [4]c.FT_Face = @splat(null);
        for (0..4) |i| {
            const style: Style = @fromBackingInt(@intCast(i));
            const path = matchFont(gpa, fam_z, style, null) catch null;
            if (path) |p| {
                defer gpa.free(p);
                var face: c.FT_Face = null;
                if (c.FT_New_Face(ft, p.ptr, 0, &face) == 0) {
                    _ = c.FT_Set_Pixel_Sizes(face, 0, @intFromFloat(@round(px)));
                    faces[i] = face;
                }
            }
            if (faces[i] == null and i > 0) faces[i] = faces[0];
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
        const f: Font = .{
            .gpa = gpa,
            .ft = ft,
            .faces = faces,
            .family = fam_z,
            .pixel_size = px,
            .cell_w = cell_w,
            .cell_h = cell_h,
            .baseline = ascent,
            .underline_y = @min(@as(i32, @intCast(cell_h -| line_h)), ascent + @max(1, @divTrunc(descent, 2))),
            .strike_y = @divTrunc(ascent * 2, 3),
            .line_h = line_h,
        };
        return f;
    }

    pub fn deinit(f: *Font) void {
        var it = f.fallbacks.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != null) _ = c.FT_Done_Face(e.value_ptr.*);
            f.gpa.free(e.key_ptr.*);
        }
        f.fallbacks.deinit(f.gpa);
        for (f.faces, 0..) |face, i| {
            if (face == null) continue;
            var dup = false;
            for (0..i) |j| if (f.faces[j] == face) {
                dup = true;
                break;
            };
            if (!dup) _ = c.FT_Done_Face(face);
        }
        _ = c.FT_Done_FreeType(f.ft);
        f.gpa.free(f.family);
        f.scratch.deinit(f.gpa);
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

    fn fallbackFace(f: *Font, cp: u21, style: Style) ?c.FT_Face {
        const path = matchFont(f.gpa, f.family, style, cp) catch return null;
        if (f.fallbacks.get(path)) |cached| {
            f.gpa.free(path);
            return cached;
        }
        var face: c.FT_Face = null;
        if (c.FT_New_Face(f.ft, path.ptr, 0, &face) != 0) {
            f.gpa.free(path);
            return null;
        }
        _ = c.FT_Set_Pixel_Sizes(face, 0, @intFromFloat(@round(f.pixel_size)));
        f.fallbacks.put(f.gpa, path, face) catch {
            _ = c.FT_Done_Face(face);
            f.gpa.free(path);
            return null;
        };
        return face;
    }

    pub fn rasterize(f: *Font, cp: u21, style: Style, cells: u32) !?Bitmap {
        var face = f.faces[@backingInt(style)];
        var gid = c.FT_Get_Char_Index(face, cp);
        if (gid == 0) {
            if (f.fallbackFace(cp, style)) |fb| {
                face = fb;
                gid = c.FT_Get_Char_Index(face, cp);
            }
        }
        if (gid == 0) return null;

        const flags = c.FT_LOAD_RENDER | c.FT_LOAD_TARGET_LCD;
        if (c.FT_Load_Glyph(face, gid, flags) != 0) {
            if (c.FT_Load_Glyph(face, gid, c.FT_LOAD_RENDER) != 0) return null;
        }
        const slot = face.*.glyph;
        const bm = slot.*.bitmap;
        if (bm.width == 0 or bm.rows == 0 or bm.buffer == null) return null;

        var w: u32 = bm.width;
        const h: u32 = bm.rows;
        const is_lcd = bm.pixel_mode == c.FT_PIXEL_MODE_LCD;
        if (is_lcd) w = bm.width / 3;
        if (w == 0 or h == 0) return null;

        const max_w = f.cell_w * @max(1, cells);
        _ = max_w;
        try f.scratch.resize(f.gpa, w * h * 3);
        const pitch: usize = @intCast(@abs(bm.pitch));
        for (0..h) |y| {
            const src_row = bm.buffer + y * pitch;
            const dst_row = f.scratch.items[y * w * 3 ..][0 .. w * 3];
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
            .data = f.scratch.items[0 .. w * h * 3],
        };
    }
};
