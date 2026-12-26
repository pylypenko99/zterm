//! Platform-independent frame builder: turns the terminal into quads and packs the glyph atlas.
//! The GPU and font back ends are compile-time parameters, so calls into them are direct.
//!
//! Gpu needs: upload(x, y, w, h, rgba), present(clear, back, front), resize(w, h), width, height.
//! Font needs: rasterize(cp, style, cells), cell_w, cell_h, baseline, underline_y, strike_y, line_h.
const std = @import("std");
const core = @import("core");
const boxdraw = @import("boxdraw.zig");
const cellmod = core.cell;
const palette = core.palette;
const Terminal = core.terminal.Terminal;
const CursorShape = core.terminal.CursorShape;
const CursorStyle = core.terminal.CursorStyle;
const Selection = core.selection.Selection;
const Point = core.selection.Point;
const Search = core.search.Search;
const UrlSpan = core.url.Span;
const UrlHint = core.url.Hint;
const Rgb = palette.Rgb;

pub const atlas_size = 2048;

pub const FontStyle = enum(u2) { regular, bold, italic, bold_italic };

pub const Bitmap = struct {
    /// Offset from the pen position on the baseline.
    x: i32,
    y: i32,
    w: u32,
    h: u32,
    /// When false: RGB subpixel coverage (3 bytes/px). When true: straight RGBA (4 bytes/px).
    color: bool = false,
    /// Valid until the next call.
    data: []const u8,
};

pub const ShapedGlyph = struct {
    gid: u32,
    face_hash: u32,
    col_start: usize,
    span: u32,
    x_off: i16,
    y_off: i16,
};

pub const DrawImage = struct {
    id: u32,
    gen: u64,
    dst_x: i32,
    dst_y: i32,
    dst_w: i32,
    dst_h: i32,
    src_x: u32,
    src_y: u32,
    src_w: u32,
    src_h: u32,
    img_w: u32,
    img_h: u32,
    rgba: []const u8,
    z_index: i32 = 0,
};

/// Clips an inline image placement to `(clip_x, clip_y, clip_w, clip_h)`,
/// proportionally cropping its source rectangle so images never bleed across split borders.
pub fn clipDrawImage(im: DrawImage, clip_x: i32, clip_y: i32, clip_w: i32, clip_h: i32) ?DrawImage {
    if (im.dst_w <= 0 or im.dst_h <= 0 or im.img_w == 0 or im.img_h == 0 or clip_w <= 0 or clip_h <= 0) return null;
    const nx0 = @max(im.dst_x, clip_x);
    const ny0 = @max(im.dst_y, clip_y);
    const nx1 = @min(im.dst_x + im.dst_w, clip_x + clip_w);
    const ny1 = @min(im.dst_y + im.dst_h, clip_y + clip_h);
    if (nx1 <= nx0 or ny1 <= ny0) return null;

    const orig_sw = if (im.src_w > 0) @min(im.src_w, im.img_w -| im.src_x) else im.img_w -| im.src_x;
    const orig_sh = if (im.src_h > 0) @min(im.src_h, im.img_h -| im.src_y) else im.img_h -| im.src_y;
    if (orig_sw == 0 or orig_sh == 0) return null;

    const dw: u64 = @intCast(im.dst_w);
    const dh: u64 = @intCast(im.dst_h);
    var nsx = im.src_x + @as(u32, @intCast(@divTrunc(@as(u64, @intCast(nx0 - im.dst_x)) * orig_sw, dw)));
    var nsy = im.src_y + @as(u32, @intCast(@divTrunc(@as(u64, @intCast(ny0 - im.dst_y)) * orig_sh, dh)));
    var nsw = @max(@as(u32, 1), @as(u32, @intCast(@divTrunc(@as(u64, @intCast(nx1 - nx0)) * orig_sw, dw))));
    var nsh = @max(@as(u32, 1), @as(u32, @intCast(@divTrunc(@as(u64, @intCast(ny1 - ny0)) * orig_sh, dh))));
    nsx = @min(nsx, im.img_w - 1);
    nsy = @min(nsy, im.img_h - 1);
    nsw = @min(nsw, im.img_w - nsx);
    nsh = @min(nsh, im.img_h - nsy);

    var out = im;
    out.dst_x = nx0;
    out.dst_y = ny0;
    out.dst_w = nx1 - nx0;
    out.dst_h = ny1 - ny0;
    out.src_x = nsx;
    out.src_y = nsy;
    out.src_w = nsw;
    out.src_h = nsh;
    return out;
}

pub const OverlayItem = struct {
    label: []const u8,
    shortcut: []const u8 = "",
    selected: bool = false,
};

pub const Overlay = struct {
    title: []const u8,
    prompt: ?[]const u8 = null,
    items: []const OverlayItem = &.{},
    footer: ?[]const u8 = null,
};

pub const ConfigEditorRowKind = enum { toggle, choice, number, text };

pub const ConfigEditorRow = struct {
    label: []const u8,
    value: []const u8,
    kind: ConfigEditorRowKind = .choice,
    selected: bool = false,
    modified: bool = false,
    editing: bool = false,
};

pub const ConfigEditorView = struct {
    tabs: [5][]const u8,
    active_tab: usize,
    rows: []const ConfigEditorRow,
    scroll_top: usize,
    total_rows: usize,
    modified_count: usize,
    status_text: []const u8,
    status_ok: bool = false,
    status_error: bool = false,
    editing_text: bool = false,
};

pub const UiRect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn contains(r: UiRect, px: i32, py: i32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }
};

pub const ConfigEditorLayout = struct {
    box: UiRect,
    tabs: [5]UiRect,
    list_y: i32,
    row_h: i32,
    vis_rows: usize,
    val_x0: i32,
    val_x1: i32,
    status_y: i32,
    btns: [4]UiRect,
};

/// Computes screen-space geometry for the graphical config editor panel and its interactive controls.
pub fn configEditorLayout(area_x: i32, area_y: i32, area_w: i32, area_h: i32, cell_w: u32, cell_h: u32) ConfigEditorLayout {
    const cw: i32 = @intCast(@max(1, cell_w));
    const ch: i32 = @intCast(@max(1, cell_h));
    const pad_x = cw;
    const pad_y = @max(4, @divTrunc(ch, 3));
    const row_h = ch + 4;
    const tab_h = ch + 6;
    const header_h = ch + 6;
    const status_h = ch + 4;
    const btn_h = ch + 6;

    const avail_w = @max(cw * 20, area_w - 16);
    const want_w = std.math.clamp(@divTrunc(area_w * 68, 100), cw * 48, cw * 74);
    const box_w = @min(avail_w, want_w);

    const overhead = pad_y * 2 + header_h + tab_h + status_h + btn_h + 12;
    const max_vis: usize = 10;
    const avail_list_h = @max(row_h * 3, area_h - 16 - overhead);
    const vis_rows: usize = @min(max_vis, @max(3, @as(usize, @intCast(@divTrunc(avail_list_h, row_h)))));
    const box_h = @min(@max(120, area_h - 16), overhead + @as(i32, @intCast(vis_rows)) * row_h);

    const bx = area_x + @divTrunc(area_w - box_w, 2);
    const by = area_y + @divTrunc(area_h - box_h, 2);

    const inner_x = bx + pad_x;
    const inner_w = @max(40, box_w - pad_x * 2);

    const tab_y = by + pad_y + header_h;
    var tabs: [5]UiRect = undefined;
    const tw = @max(1, @divTrunc(inner_w, 5));
    for (0..5) |i| {
        const tx = inner_x + @as(i32, @intCast(i)) * tw;
        const w = if (i == 4) inner_x + inner_w - tx else tw;
        tabs[i] = .{ .x = tx, .y = tab_y, .w = w, .h = tab_h };
    }

    const list_y = tab_y + tab_h + 4;
    const val_w = @max(cw * 14, @divTrunc(inner_w * 42, 100));
    const val_x1 = inner_x + inner_w;
    const val_x0 = val_x1 - val_w;

    const btn_y = by + box_h - pad_y - btn_h;
    const status_y = btn_y - status_h - 2;

    const gap: i32 = @max(4, @divTrunc(cw, 2));
    const bw = @max(10, @divTrunc(inner_w - gap * 3, 4));
    var btns: [4]UiRect = undefined;
    for (0..4) |i| {
        const x = inner_x + @as(i32, @intCast(i)) * (bw + gap);
        const w = if (i == 3) inner_x + inner_w - x else bw;
        btns[i] = .{ .x = x, .y = btn_y, .w = w, .h = btn_h };
    }

    return .{
        .box = .{ .x = bx, .y = by, .w = box_w, .h = box_h },
        .tabs = tabs,
        .list_y = list_y,
        .row_h = row_h,
        .vis_rows = vis_rows,
        .val_x0 = val_x0,
        .val_x1 = val_x1,
        .status_y = status_y,
        .btns = btns,
    };
}

pub const ScrollbarGeom = struct {
    track: UiRect,
    thumb: UiRect,
};

/// Computes scrollbar track/thumb geometry inside `(area_x, area_y, area_w, area_h)`.
pub fn scrollbarGeom(
    area_x: i32,
    area_y: i32,
    area_w: i32,
    area_h: i32,
    width: i32,
    history: usize,
    visible_lines: usize,
    offset: usize,
    alt_active: bool,
    auto_hide: bool,
    min_thumb_px: i32,
) ?ScrollbarGeom {
    if (alt_active or width <= 0 or area_w <= width or area_h < 8) return null;
    if (auto_hide and history == 0) return null;
    const total = history + @max(1, visible_lines);
    const thumb_h_raw: i32 = @intCast(@divTrunc(@as(i64, area_h) * @as(i64, @intCast(@max(1, visible_lines))), @as(i64, @intCast(total))));
    const thumb_h = @min(area_h, @max(@min(area_h, min_thumb_px), thumb_h_raw));
    const travel = area_h - thumb_h;
    const thumb_y = if (history == 0 or travel == 0)
        area_y + travel
    else blk: {
        const clamped_off = @min(offset, history);
        const ratio_num = history - clamped_off;
        break :blk area_y + @as(i32, @intCast(@divTrunc(@as(i64, travel) * @as(i64, @intCast(ratio_num)), @as(i64, @intCast(history)))));
    };
    return .{
        .track = .{ .x = area_x + area_w - width, .y = area_y, .w = width, .h = area_h },
        .thumb = .{ .x = area_x + area_w - width, .y = thumb_y, .w = width, .h = thumb_h },
    };
}

/// Maps a pointer Y coordinate inside the scrollbar track back to scrollback `offset` (0 = bottom).
pub fn scrollbarOffsetForY(geom: ScrollbarGeom, py: i32, history: usize) usize {
    if (history == 0) return 0;
    const travel = geom.track.h - geom.thumb.h;
    if (travel <= 0) return 0;
    const half_thumb = @divTrunc(geom.thumb.h, 2);
    const rel = std.math.clamp(py - geom.track.y - half_thumb, 0, travel);
    return @intCast(@divTrunc(@as(i64, travel - rel) * @as(i64, @intCast(history)), @as(i64, travel)));
}

pub const TabInfo = struct {
    title: []const u8,
    active: bool = false,
    zoomed: bool = false,
    pinned: bool = false,
    broadcast: bool = false,
};

/// GPU instance layout, shared with the shaders.
pub const Quad = extern struct {
    x: i16,
    y: i16,
    w: u16,
    h: u16,
    u: u16 = 0,
    v: u16 = 0,
    kind: Kind = .solid,
    period: u16 = 1,
    color: [4]u8,
};
pub const Kind = enum(u16) { solid, glyph, curly, dashed, color_glyph };

const Glyph = struct { x: i16 = 0, y: i16 = 0, w: u16 = 0, h: u16 = 0, u: u16 = 0, v: u16 = 0, color: bool = false };

const CursorKey = struct {
    show: bool = false,
    x: usize = 0,
    y: usize = 0,
    focused: bool = false,
    cursor_on: bool = false,
    shape: CursorShape = .block,
    unfocused_hollow: bool = false,
};

const RowCache = struct {
    cells_ptr: ?[*]const cellmod.Cell = null,
    row_id: u64 = 0,
    py: i32 = 0,
    had_cursor: bool = false,
    had_vi_cursor: bool = false,
    had_selection: bool = false,
    had_hover: bool = false,
    had_status: bool = false,
    back: std.ArrayList(Quad) = .empty,
    front: std.ArrayList(Quad) = .empty,

    fn deinit(c: *RowCache, gpa: std.mem.Allocator) void {
        c.back.deinit(gpa);
        c.front.deinit(gpa);
    }
};

pub const Frame = struct {
    /// Lines scrolled back into history.
    offset: usize,
    focused: bool,
    cursor: CursorStyle,
    cursor_on: bool,
    unfocused_hollow: bool,
    selection: ?Selection,
    pad_x: i32,
    pad_y: i32,
    vi_cursor: ?Point = null,
    search: ?*const Search = null,
    hovered_url: ?UrlSpan = null,
    url_hints: []const UrlHint = &.{},
    hints_gen: u64 = 0,
    status_bar: ?[]const u8 = null,
    progress: core.terminal.Progress = .{},
    preedit: ?[]const u8 = null,
    overlay: ?*const Overlay = null,
    overlay_gen: u64 = 0,
    config_editor: ?*const ConfigEditorView = null,
    boxdraw_opts: boxdraw.Options = .{},
    row_cache_enabled: bool = true,
    draw_bold_with_bright: bool = false,
    cursor_thickness: f32 = 0.15,
    vi_cursor_shape: CursorShape = .block,
    glyph_offset_x: i32 = 0,
    glyph_offset_y: i32 = 0,
    scrollbar: bool = false,
    scrollbar_width: i32 = 6,
    scrollbar_auto_hide: bool = true,
    scrollbar_min_thumb_px: i32 = 24,
    dim_opacity: f32 = 1.0,
};

fn isLigatureChar(cp: u32) bool {
    if (cp >= 128) return false;
    return switch (@as(u8, @intCast(cp))) {
        '!', '#', '$', '%', '&', '*', '+', '-', '.', '/', ':', ';', '<', '=', '>', '?', '@', '\\', '^', '|', '~', '_' => true,
        else => false,
    };
}

fn isLigatureRun(cps: []const u21) bool {
    var streak: usize = 0;
    for (cps) |cp| {
        if (isLigatureChar(cp)) {
            streak += 1;
            if (streak >= 2) return true;
        } else streak = 0;
    }
    return false;
}

fn rowNeedsShaping(row: *const core.grid.Row, end: usize) bool {
    var streak: usize = 0;
    for (0..end) |x| {
        const c = row.cellAt(x);
        if (c.flags.tail or c.flags.filler) continue;
        if (c.extra != 0) return true;
        if (c.cp >= 0x0590 and c.cp <= 0x1fff) return true; // complex scripts
        if (isLigatureChar(c.cp)) {
            streak += 1;
            if (streak >= 2) return true;
        } else {
            streak = 0;
        }
    }
    return false;
}

fn hashBytes(s: ?[]const u8) u64 {
    const data = s orelse return 0;
    return std.hash.Wyhash.hash(0, data);
}

pub fn RendererFor(comptime Gpu: type, comptime Font: type) type {
    return struct {
        const Renderer = @This();

        gpa: std.mem.Allocator,
        gpu: Gpu,
        ascii: [4][128]?Glyph = @splat(@splat(null)),
        glyphs: std.AutoHashMapUnmanaged(u32, Glyph) = .empty,
        shaped_glyphs: std.AutoHashMapUnmanaged(u64, Glyph) = .empty,
        cluster_glyphs: std.AutoHashMapUnmanaged(u64, Glyph) = .empty,
        shaped_buf: std.ArrayList(ShapedGlyph) = .empty,
        run_cps: std.ArrayList(u21) = .empty,
        shelf_x: u32 = 0,
        shelf_y: u32 = 0,
        shelf_h: u32 = 0,
        atlas_full: bool = false,
        rgba_buf: std.ArrayList(u8) = .empty,
        box_buf: std.ArrayList(u8) = .empty,
        back: std.ArrayList(Quad) = .empty,
        front: std.ArrayList(Quad) = .empty,
        /// UI chrome and modal overlays drawn on top of all terminal content and inline images.
        overlay: std.ArrayList(Quad) = .empty,
        rows: std.ArrayList(RowCache) = .empty,
        cache_valid: bool = false,
        last_cols: usize = 0,
        last_pad_x: i32 = 0,
        last_cell_w: u32 = 0,
        last_cell_h: u32 = 0,
        last_alt: bool = false,
        last_first_id: u64 = 0,
        last_selection: ?Selection = null,
        last_cursor: CursorKey = .{},
        last_vi_cursor: ?Point = null,
        last_search_gen: u64 = 0,
        last_has_search: bool = false,
        last_hovered_url: ?UrlSpan = null,
        last_hints_gen: u64 = 0,
        last_status_hash: u64 = 0,
        last_has_status: bool = false,
        last_progress: core.terminal.Progress = .{},
        last_preedit_hash: u64 = 0,
        last_overlay_gen: u64 = 0,
        last_has_overlay: bool = false,
        last_boxdraw_opts: boxdraw.Options = .{},
        last_palette_gen: u64 = 0,
        last_draw_bold_bright: bool = false,
        last_cursor_thickness: f32 = 0.15,
        last_vi_cursor_shape: CursorShape = .block,
        last_glyph_offset: [2]i32 = .{ 0, 0 },
        /// Number of rows rebuilt during the most recent `build` call.
        rebuilt_rows: usize = 0,

        pub fn deinit(r: *Renderer) void {
            for (r.rows.items) |*c| c.deinit(r.gpa);
            r.rows.deinit(r.gpa);
            r.glyphs.deinit(r.gpa);
            r.shaped_glyphs.deinit(r.gpa);
            r.cluster_glyphs.deinit(r.gpa);
            r.shaped_buf.deinit(r.gpa);
            r.run_cps.deinit(r.gpa);
            r.rgba_buf.deinit(r.gpa);
            r.box_buf.deinit(r.gpa);
            r.back.deinit(r.gpa);
            r.front.deinit(r.gpa);
            r.overlay.deinit(r.gpa);
        }

        /// Submits the quads made by `build`. Needs no terminal lock.
        pub fn present(r: *Renderer, bg: Rgb) !void {
            try r.gpu.present(bg, r.back.items, r.front.items);
        }

        /// Forgets all glyphs, for example after a font size change.
        pub fn clearAtlas(r: *Renderer) void {
            r.ascii = @splat(@splat(null));
            r.glyphs.clearRetainingCapacity();
            r.shaped_glyphs.clearRetainingCapacity();
            r.cluster_glyphs.clearRetainingCapacity();
            r.shelf_x = 0;
            r.shelf_y = 0;
            r.shelf_h = 0;
            r.atlas_full = false;
            r.cache_valid = false;
        }

        fn packBitmap(r: *Renderer, b: Bitmap) Glyph {
            if (b.w == 0 or b.h == 0 or b.w > atlas_size or b.h > atlas_size) return .{};
            if (r.shelf_x + b.w > atlas_size) {
                r.shelf_x = 0;
                r.shelf_y += r.shelf_h + 1;
                r.shelf_h = 0;
            }
            if (r.shelf_y + b.h > atlas_size) {
                r.atlas_full = true;
                return .{};
            }
            if (b.color) {
                r.gpu.upload(r.shelf_x, r.shelf_y, b.w, b.h, b.data);
            } else {
                r.rgba_buf.resize(r.gpa, b.w * b.h * 4) catch return .{};
                for (0..b.w * b.h) |i| {
                    r.rgba_buf.items[i * 4 ..][0..3].* = b.data[i * 3 ..][0..3].*;
                    r.rgba_buf.items[i * 4 + 3] = 255;
                }
                r.gpu.upload(r.shelf_x, r.shelf_y, b.w, b.h, r.rgba_buf.items);
            }
            const g: Glyph = .{
                .x = @intCast(b.x),
                .y = @intCast(b.y),
                .w = @intCast(b.w),
                .h = @intCast(b.h),
                .u = @intCast(r.shelf_x),
                .v = @intCast(r.shelf_y),
                .color = b.color,
            };
            r.shelf_x += b.w + 1;
            r.shelf_h = @max(r.shelf_h, b.h);
            return g;
        }

        fn addGlyph(r: *Renderer, font: *Font, cp: u21, style: FontStyle, cells: u32) Glyph {
            const b_opt: ?Bitmap = if (cells == 1 and boxdraw.isBoxWith(cp, r.last_boxdraw_opts))
                boxdraw.rasterize(r.gpa, &r.box_buf, cp, font.cell_w, font.cell_h, font.baseline) catch return .{}
            else
                font.rasterize(cp, style, cells) catch return .{};
            const b = b_opt orelse return .{};
            return r.packBitmap(b);
        }

        fn shapedGlyph(r: *Renderer, font: *Font, gid: u32, face_hash: u32, style: FontStyle, cells: u32) Glyph {
            const key: u64 = @as(u64, face_hash) << 32 | @as(u64, gid) | (@as(u64, @backingInt(style)) << 28) | (@as(u64, @min(cells, 7)) << 24);
            if (r.shaped_glyphs.get(key)) |g| return g;
            const b_opt = font.rasterizeGlyphId(gid, style, cells) catch return .{};
            const b = b_opt orelse return .{};
            const g = r.packBitmap(b);
            if (!r.atlas_full) r.shaped_glyphs.put(r.gpa, key, g) catch {};
            return g;
        }

        fn putCluster(
            r: *Renderer,
            list: *std.ArrayList(Quad),
            font: *Font,
            cp: u21,
            comb: [8]u32,
            style: FontStyle,
            span: u32,
            gx: i32,
            gy: i32,
            fg: Rgb,
        ) !bool {
            if (comptime !@hasDecl(Font, "rasterizeCluster")) return false;
            if (comb[0] == 0) return false;
            var cps: [9]u21 = undefined;
            cps[0] = cp;
            var n: usize = 1;
            for (comb) |m| {
                if (m == 0) break;
                cps[n] = @intCast(m);
                n += 1;
            }
            if (n < 2) return false;
            var h = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
            h.update(&.{ @backingInt(style), @intCast(@min(span, 255)) });
            h.update(std.mem.sliceAsBytes(cps[0..n]));
            const key = h.final();
            const g: Glyph = if (r.cluster_glyphs.get(key)) |cached|
                cached
            else blk: {
                const b_opt = font.rasterizeCluster(cps[0..n], style, span) catch null;
                const packed_g = if (b_opt) |b| r.packBitmap(b) else Glyph{};
                if (!r.atlas_full) r.cluster_glyphs.put(r.gpa, key, packed_g) catch {};
                break :blk packed_g;
            };
            if (g.w == 0) return false;
            try list.append(r.gpa, .{
                .x = @intCast(gx + g.x),
                .y = @intCast(gy + font.baseline + g.y),
                .w = g.w,
                .h = g.h,
                .u = g.u,
                .v = g.v,
                .kind = if (g.color) .color_glyph else .glyph,
                .color = rgba(fg),
            });
            return true;
        }

        fn glyph(r: *Renderer, font: *Font, cp: u21, style: FontStyle, cells: u32) Glyph {
            const s = @backingInt(style);
            if (cp < 128) {
                if (r.ascii[s][cp]) |g| return g;
                const g = r.addGlyph(font, cp, style, cells);
                if (!r.atlas_full) r.ascii[s][cp] = g;
                return g;
            }
            const key = @as(u32, cp) | @as(u32, s) << 21 | cells << 23;
            if (r.glyphs.get(key)) |g| return g;
            const g = r.addGlyph(font, cp, style, cells);
            if (!r.atlas_full) r.glyphs.put(r.gpa, key, g) catch {};
            return g;
        }

        fn resolve(p: *const palette.Palette, col: cellmod.Color, default: Rgb) Rgb {
            return switch (col.kind) {
                .indexed => p.table[col.a],
                .rgb => .{ .r = col.a, .g = col.g, .b = col.b },
                else => default,
            };
        }

        fn rgba(v: Rgb) [4]u8 {
            return .{ v.r, v.g, v.b, 255 };
        }

        fn resizeRows(r: *Renderer, lines: usize) !void {
            if (r.rows.items.len > lines) {
                for (r.rows.items[lines..]) |*c| c.deinit(r.gpa);
                r.rows.items.len = lines;
            } else {
                const old = r.rows.items.len;
                try r.rows.resize(r.gpa, lines);
                for (r.rows.items[old..]) |*c| c.* = .{};
            }
        }

        /// Builds the quads for a frame, rebuilding only changed rows. The caller holds the terminal lock.
        pub fn build(r: *Renderer, t: *Terminal, font: *Font, f: Frame) !void {
            r.back.clearRetainingCapacity();
            r.front.clearRetainingCapacity();
            r.overlay.clearRetainingCapacity();
            r.rebuilt_rows = 0;

            const g = t.screen();
            const cw: i32 = @intCast(font.cell_w);
            const ch: i32 = @intCast(font.cell_h);
            const first = g.history() - @min(f.offset, g.history());
            const first_id = g.evicted + first;
            const show_cursor = t.modes.cursor_visible and f.offset == 0 and f.vi_cursor == null;
            const cur_key: CursorKey = .{
                .show = show_cursor,
                .x = t.cur.pos.x,
                .y = t.cur.pos.y,
                .focused = f.focused,
                .cursor_on = f.cursor_on,
                .shape = f.cursor.shape,
                .unfocused_hollow = f.unfocused_hollow,
            };

            const has_search = f.search != null;
            const search_gen: u64 = if (f.search) |s| s.gen else 0;
            const search_changed = has_search != r.last_has_search or search_gen != r.last_search_gen;
            const has_status = f.status_bar != null;
            const status_hash = hashBytes(f.status_bar);
            const status_changed = has_status != r.last_has_status or status_hash != r.last_status_hash;
            const hover_changed = !std.meta.eql(f.hovered_url, r.last_hovered_url);
            const hints_changed = f.hints_gen != r.last_hints_gen;
            const vi_changed = !std.meta.eql(f.vi_cursor, r.last_vi_cursor);
            const preedit_hash = hashBytes(f.preedit);
            const preedit_changed = preedit_hash != r.last_preedit_hash;
            const has_overlay = f.overlay != null;
            const overlay_changed = has_overlay != r.last_has_overlay or f.overlay_gen != r.last_overlay_gen;

            const boxdraw_changed = !std.meta.eql(f.boxdraw_opts, r.last_boxdraw_opts);
            if (boxdraw_changed) {
                r.last_boxdraw_opts = f.boxdraw_opts;
                r.glyphs.clearRetainingCapacity();
                r.cache_valid = false;
            }
            const invalidate_all = !r.cache_valid or
                !f.row_cache_enabled or
                r.rows.items.len != g.lines or
                r.last_cols != g.cols or
                r.last_pad_x != f.pad_x or
                r.last_cell_w != font.cell_w or
                r.last_cell_h != font.cell_h or
                r.last_alt != t.alt_active or
                search_changed or
                hints_changed or
                preedit_changed or
                t.palette_gen != r.last_palette_gen or
                f.draw_bold_with_bright != r.last_draw_bold_bright or
                f.cursor_thickness != r.last_cursor_thickness or
                f.vi_cursor_shape != r.last_vi_cursor_shape or
                f.glyph_offset_x != r.last_glyph_offset[0] or
                f.glyph_offset_y != r.last_glyph_offset[1];

            try r.resizeRows(g.lines);

            if (!invalidate_all and first_id != r.last_first_id) {
                if (first_id > r.last_first_id) {
                    const diff = first_id - r.last_first_id;
                    if (diff < g.lines) {
                        const d: usize = @intCast(diff);
                        std.mem.rotate(RowCache, r.rows.items, d);
                        for (r.rows.items[g.lines - d ..]) |*c| c.cells_ptr = null;
                    } else {
                        for (r.rows.items) |*c| c.cells_ptr = null;
                    }
                } else {
                    const diff = r.last_first_id - first_id;
                    if (diff < g.lines) {
                        const d: usize = @intCast(diff);
                        std.mem.rotate(RowCache, r.rows.items, g.lines - d);
                        for (r.rows.items[0..d]) |*c| c.cells_ptr = null;
                    } else {
                        for (r.rows.items) |*c| c.cells_ptr = null;
                    }
                }
            }

            const sel_changed = !std.meta.eql(f.selection, r.last_selection);
            const cur_changed = !std.meta.eql(cur_key, r.last_cursor);

            for (0..g.lines) |y| {
                const row = g.abs(first + y);
                const row_id = first_id + y;
                const py: i32 = f.pad_y + @as(i32, @intCast(y)) * ch;
                const is_cur_row = show_cursor and y == t.cur.pos.y;
                const is_vi_row = if (f.vi_cursor) |vp| vp.row == row_id else false;
                const is_status_row = has_status and y + 1 == g.lines;
                const row_has_sel = if (f.selection) |s| row_id >= s.start.row and row_id <= s.end.row else false;
                const row_has_search = if (f.search) |s| s.rowHasMatch(row_id) else false;
                const row_has_hover = if (f.hovered_url) |h| h.intersectsRow(row_id) else false;
                const c = &r.rows.items[y];

                const need_rebuild = invalidate_all or
                    row.dirty or
                    c.cells_ptr != row.cells.ptr or
                    c.row_id != row_id or
                    (is_cur_row and (!c.had_cursor or cur_changed)) or
                    (!is_cur_row and c.had_cursor) or
                    (is_vi_row and (!c.had_vi_cursor or vi_changed)) or
                    (!is_vi_row and c.had_vi_cursor) or
                    (is_status_row and (!c.had_status or status_changed)) or
                    (!is_status_row and c.had_status) or
                    (hover_changed and (c.had_hover or row_has_hover)) or
                    (sel_changed and (c.had_selection or row_has_sel));

                if (need_rebuild) {
                    if (is_status_row) {
                        try r.buildStatusRow(c, t, font, f.status_bar.?, f.pad_x, py, cw, ch, g.cols);
                    } else {
                        try r.buildRow(c, t, font, f, row, row_id, y, py, cw, ch, is_cur_row, is_vi_row, row_has_sel, row_has_search, row_has_hover, g.cols);
                    }
                    c.cells_ptr = row.cells.ptr;
                    c.row_id = row_id;
                    c.py = py;
                    c.had_cursor = is_cur_row;
                    c.had_vi_cursor = is_vi_row;
                    c.had_status = is_status_row;
                    c.had_hover = row_has_hover;
                    c.had_selection = row_has_sel;
                    if (!r.atlas_full) row.dirty = false;
                    r.rebuilt_rows += 1;
                } else if (c.py != py) {
                    const dy: i16 = @intCast(py - c.py);
                    for (c.back.items) |*q| q.y +%= dy;
                    for (c.front.items) |*q| q.y +%= dy;
                    c.py = py;
                }

                try r.back.appendSlice(r.gpa, c.back.items);
                try r.front.appendSlice(r.gpa, c.front.items);
            }

            // Overlays appended on top of cached rows AND inline images.
            if (f.scrollbar) {
                const area_w: i32 = @intCast(if (comptime @hasDecl(Gpu, "getWidth")) r.gpu.getWidth() else r.gpu.width);
                const area_h: i32 = @intCast(if (comptime @hasDecl(Gpu, "getHeight")) r.gpu.getHeight() else r.gpu.height);
                try r.drawScrollbar(&r.overlay, 0, 0, area_w, area_h, t, f);
            }
            if (f.progress.state != .hidden) {
                try r.drawProgressBar(&r.overlay, f.progress, f.pad_x, f.pad_y, @as(i32, @intCast(g.cols)) * cw, t.colors);
            }
            if (f.preedit) |pe| if (pe.len > 0 and f.offset == 0) {
                const px = f.pad_x + @as(i32, @intCast(t.cur.pos.x)) * cw;
                const py = f.pad_y + @as(i32, @intCast(t.cur.pos.y)) * ch;
                try r.drawPreedit(&r.overlay, font, pe, px, py, @as(i32, @intCast(g.cols)) * cw + f.pad_x, t.colors);
            };
            if (f.overlay) |ov| {
                const area_w: i32 = @intCast(if (comptime @hasDecl(Gpu, "getWidth")) r.gpu.getWidth() else r.gpu.width);
                const area_h: i32 = @intCast(if (comptime @hasDecl(Gpu, "getHeight")) r.gpu.getHeight() else r.gpu.height);
                try r.drawOverlay(&r.overlay, font, ov, 0, 0, area_w, area_h, t.colors);
            }
            if (f.config_editor) |ce| {
                const area_w: i32 = @intCast(if (comptime @hasDecl(Gpu, "getWidth")) r.gpu.getWidth() else r.gpu.width);
                const area_h: i32 = @intCast(if (comptime @hasDecl(Gpu, "getHeight")) r.gpu.getHeight() else r.gpu.height);
                try r.drawConfigEditor(&r.overlay, font, ce, 0, 0, area_w, area_h, t.colors);
            }
            _ = overlay_changed;

            r.cache_valid = !r.atlas_full;
            r.last_cols = g.cols;
            r.last_pad_x = f.pad_x;
            r.last_cell_w = font.cell_w;
            r.last_cell_h = font.cell_h;
            r.last_alt = t.alt_active;
            r.last_first_id = first_id;
            r.last_selection = f.selection;
            r.last_cursor = cur_key;
            r.last_vi_cursor = f.vi_cursor;
            r.last_search_gen = search_gen;
            r.last_has_search = has_search;
            r.last_hovered_url = f.hovered_url;
            r.last_hints_gen = f.hints_gen;
            r.last_status_hash = status_hash;
            r.last_has_status = has_status;
            r.last_progress = f.progress;
            r.last_preedit_hash = preedit_hash;
            r.last_overlay_gen = f.overlay_gen;
            r.last_has_overlay = has_overlay;
            r.last_palette_gen = t.palette_gen;
            r.last_draw_bold_bright = f.draw_bold_with_bright;
            r.last_cursor_thickness = f.cursor_thickness;
            r.last_vi_cursor_shape = f.vi_cursor_shape;
            r.last_glyph_offset = .{ f.glyph_offset_x, f.glyph_offset_y };
        }

        /// Begins a multi-pane / tab-bar frame that shares this renderer's glyph atlas.
        pub fn beginMulti(r: *Renderer) void {
            r.back.clearRetainingCapacity();
            r.front.clearRetainingCapacity();
            r.overlay.clearRetainingCapacity();
            r.rebuilt_rows = 0;
        }

        /// Draws one pane inside `(rect_x, rect_y, rect_w, rect_h)` without invalidating the shared glyph atlas.
        pub fn addPane(
            r: *Renderer,
            t: *Terminal,
            font: *Font,
            f: Frame,
            rect_x: i32,
            rect_y: i32,
            rect_w: i32,
            rect_h: i32,
            draw_border: bool,
        ) !void {
            const g = t.screen();
            const cw: i32 = @intCast(font.cell_w);
            const ch: i32 = @intCast(font.cell_h);
            const first = g.history() - @min(f.offset, g.history());
            const first_id = g.evicted + first;
            const show_cursor = t.modes.cursor_visible and f.offset == 0 and f.vi_cursor == null;
            const has_status = f.status_bar != null;

            // Fill pane background if distinct from clear bg.
            try r.back.append(r.gpa, solid(rect_x, rect_y, rect_w, rect_h, t.colors.bg));

            var tmp: RowCache = .{};
            defer tmp.deinit(r.gpa);
            for (0..g.lines) |y| {
                const row = g.abs(first + y);
                const row_id = first_id + y;
                const py: i32 = f.pad_y + @as(i32, @intCast(y)) * ch;
                const is_cur_row = show_cursor and y == t.cur.pos.y;
                const is_vi_row = if (f.vi_cursor) |vp| vp.row == row_id else false;
                const is_status_row = has_status and y + 1 == g.lines;
                const row_has_sel = if (f.selection) |s| row_id >= s.start.row and row_id <= s.end.row else false;
                const row_has_search = if (f.search) |s| s.rowHasMatch(row_id) else false;
                const row_has_hover = if (f.hovered_url) |h| h.intersectsRow(row_id) else false;
                if (is_status_row) {
                    try r.buildStatusRow(&tmp, t, font, f.status_bar.?, f.pad_x, py, cw, ch, g.cols);
                } else {
                    try r.buildRow(&tmp, t, font, f, row, row_id, y, py, cw, ch, is_cur_row, is_vi_row, row_has_sel, row_has_search, row_has_hover, g.cols);
                }
                try r.back.appendSlice(r.gpa, tmp.back.items);
                try r.front.appendSlice(r.gpa, tmp.front.items);
                r.rebuilt_rows += 1;
            }
            if (f.progress.state != .hidden) {
                try r.drawProgressBar(&r.overlay, f.progress, rect_x, rect_y, rect_w, t.colors);
            }
            if (f.preedit) |pe| if (pe.len > 0 and f.offset == 0) {
                const px = f.pad_x + @as(i32, @intCast(t.cur.pos.x)) * cw;
                const py = f.pad_y + @as(i32, @intCast(t.cur.pos.y)) * ch;
                try r.drawPreedit(&r.overlay, font, pe, px, py, rect_x + rect_w, t.colors);
            };
            if (f.scrollbar) {
                try r.drawScrollbar(&r.overlay, rect_x, rect_y, rect_w, rect_h, t, f);
            }
            if (draw_border and !f.focused and f.dim_opacity < 0.999) {
                const alpha: u8 = @intFromFloat(std.math.clamp((1.0 - f.dim_opacity) * 255.0, 0.0, 220.0));
                if (alpha > 0) {
                    try r.overlay.append(r.gpa, .{
                        .x = @intCast(std.math.clamp(rect_x, -32768, 32767)),
                        .y = @intCast(std.math.clamp(rect_y, -32768, 32767)),
                        .w = @intCast(@min(@max(0, rect_w), 65535)),
                        .h = @intCast(@min(@max(0, rect_h), 65535)),
                        .kind = .solid,
                        .color = .{ t.colors.bg.r, t.colors.bg.g, t.colors.bg.b, alpha },
                    });
                }
            }
            if (draw_border) {
                const bcol = if (f.focused) t.colors.pane.active_border else t.colors.pane.inactive_border;
                try r.outline(&r.overlay, rect_x, rect_y, rect_w, rect_h, bcol);
            }
            if (f.overlay) |ov| {
                try r.drawOverlay(&r.overlay, font, ov, rect_x, rect_y, rect_w, rect_h, t.colors);
            }
            if (f.config_editor) |ce| {
                try r.drawConfigEditor(&r.overlay, font, ce, rect_x, rect_y, rect_w, rect_h, t.colors);
            }
        }

        /// Draws a compact tab bar at the top of the window.
        pub fn addTabBar(r: *Renderer, font: *Font, tabs: []const TabInfo, width: i32, bar_h: i32, colors: palette.Palette) !void {
            if (tabs.len == 0 or bar_h <= 0) return;
            const cw: i32 = @intCast(font.cell_w);
            const ch: i32 = @intCast(font.cell_h);
            const bg_bar = colors.tabs.bg;
            const bg_act = colors.tabs.active_bg orelse colors.bg;
            const fg_act = colors.tabs.active_fg orelse colors.fg;
            const accent = colors.tabs.accent;
            const sep = colors.tabs.separator;
            try r.overlay.append(r.gpa, solid(0, 0, width, bar_h, bg_bar));
            const tw = @max(1, @divTrunc(width, @as(i32, @intCast(tabs.len))));
            for (tabs, 0..) |tab, i| {
                const tx: i32 = @as(i32, @intCast(i)) * tw;
                const w = if (i + 1 == tabs.len) width - tx else tw;
                if (tab.active) {
                    try r.overlay.append(r.gpa, solid(tx, 0, w, bar_h, bg_act));
                    try r.overlay.append(r.gpa, solid(tx, bar_h - 2, w, 2, accent));
                }
                if (tab.pinned) {
                    try r.overlay.append(r.gpa, solid(tx, 0, w, 2, accent));
                }
                if (i > 0) try r.overlay.append(r.gpa, solid(tx, 2, 1, bar_h - 4, sep));
                const ty = @divTrunc(bar_h - ch, 2);
                const max_chars: usize = @intCast(@max(0, @divTrunc(w - cw, cw)));
                var buf: [128]u8 = undefined;
                const txt = std.fmt.bufPrint(&buf, "{s}{d}: {s}{s}{s}", .{
                    if (tab.pinned) "[P] " else "",
                    i + 1,
                    tab.title,
                    if (tab.zoomed) " [Z]" else "",
                    if (tab.broadcast) " [BCAST]" else "",
                }) catch tab.title;
                try r.drawText(&r.overlay, font, txt, tx + @divTrunc(cw, 2), ty, max_chars, if (tab.active) fg_act else colors.tabs.inactive_fg);
            }
        }

        fn drawText(r: *Renderer, list: *std.ArrayList(Quad), font: *Font, text: []const u8, x: i32, y: i32, max_cols: usize, fg: Rgb) !void {
            const cw: i32 = @intCast(font.cell_w);
            var col: usize = 0;
            var it = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (it.nextCodepoint()) |cp| {
                if (col >= max_cols) break;
                if (cp > ' ') {
                    try r.putGlyph(list, font, cp, .regular, 1, x + @as(i32, @intCast(col)) * cw, y, fg);
                }
                col += 1;
            }
        }

        fn drawScrollbar(r: *Renderer, list: *std.ArrayList(Quad), area_x: i32, area_y: i32, area_w: i32, area_h: i32, t: *Terminal, f: Frame) !void {
            const g = t.screen();
            const geom = scrollbarGeom(
                area_x,
                area_y,
                area_w,
                area_h,
                f.scrollbar_width,
                g.history(),
                g.lines,
                f.offset,
                t.alt_active,
                f.scrollbar_auto_hide,
                f.scrollbar_min_thumb_px,
            ) orelse return;
            try list.append(r.gpa, .{
                .x = @intCast(std.math.clamp(geom.track.x, -32768, 32767)),
                .y = @intCast(std.math.clamp(geom.track.y, -32768, 32767)),
                .w = @intCast(@min(@max(0, geom.track.w), 65535)),
                .h = @intCast(@min(@max(0, geom.track.h), 65535)),
                .kind = .solid,
                .color = .{ t.colors.fg.r, t.colors.fg.g, t.colors.fg.b, 26 },
            });
            const thumb_col = t.colors.tabs.accent;
            try list.append(r.gpa, .{
                .x = @intCast(std.math.clamp(geom.thumb.x, -32768, 32767)),
                .y = @intCast(std.math.clamp(geom.thumb.y, -32768, 32767)),
                .w = @intCast(@min(@max(0, geom.thumb.w), 65535)),
                .h = @intCast(@min(@max(0, geom.thumb.h), 65535)),
                .kind = .solid,
                .color = .{ thumb_col.r, thumb_col.g, thumb_col.b, 140 },
            });
        }

        fn drawProgressBar(r: *Renderer, list: *std.ArrayList(Quad), prog: core.terminal.Progress, x: i32, y: i32, w: i32, colors: palette.Palette) !void {
            if (w <= 0) return;
            const h: i32 = 3;
            const col: Rgb = switch (prog.state) {
                .hidden => return,
                .normal => palette.hex(0x6a9fb5),
                .@"error" => palette.hex(0xac4242),
                .paused => palette.hex(0xf4bf75),
                .indeterminate => palette.hex(0x90a959),
            };
            try list.append(r.gpa, solid(x, y, w, h, colors.bg));
            const frac: i32 = if (prog.state == .indeterminate) @divTrunc(w, 3) else @divTrunc(w * @as(i32, prog.value), 100);
            const bw = @max(if (prog.value > 0 or prog.state == .indeterminate) @as(i32, 4) else 0, frac);
            if (bw > 0) try list.append(r.gpa, solid(x, y, @min(w, bw), h, col));
        }

        fn drawPreedit(r: *Renderer, list: *std.ArrayList(Quad), font: *Font, text: []const u8, x: i32, y: i32, max_x: i32, colors: palette.Palette) !void {
            const cw: i32 = @intCast(font.cell_w);
            const ch: i32 = @intCast(font.cell_h);
            const max_cols: usize = @intCast(@max(0, @divTrunc(max_x - x, cw)));
            if (max_cols == 0) return;
            var nchars: usize = 0;
            var it = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (it.nextCodepoint()) |_| {
                if (nchars >= max_cols) break;
                nchars += 1;
            }
            const pw = @as(i32, @intCast(nchars)) * cw;
            try list.append(r.gpa, solid(x, y, pw, ch, palette.hex(0x2d2d44)));
            try r.drawText(list, font, text, x, y, max_cols, colors.fg);
            try list.append(r.gpa, solid(x, y + font.underline_y, pw, @intCast(@max(1, font.line_h)), palette.hex(0xf4bf75)));
        }

        fn drawOverlay(r: *Renderer, list: *std.ArrayList(Quad), font: *Font, ov: *const Overlay, area_x: i32, area_y: i32, area_w: i32, area_h: i32, colors: palette.Palette) !void {
            const pui = colors.palette_ui;
            const cw: i32 = @intCast(font.cell_w);
            const ch: i32 = @intCast(font.cell_h);
            const pad_x: i32 = cw;
            const pad_y: i32 = @divTrunc(ch, 2);
            const box_cols: i32 = @intCast(std.math.clamp(@divTrunc(area_w * 3, 4 * @max(1, cw)), 24, 72));
            const box_w = @min(area_w - 8, box_cols * cw + pad_x * 2);
            const line_rows: i32 = 1 + @as(i32, if (ov.prompt != null) 1 else 0) + @as(i32, @intCast(ov.items.len)) + @as(i32, if (ov.footer != null) 1 else 0);
            const box_h = @min(area_h - 8, line_rows * (ch + 2) + pad_y * 2 + 4);
            const bx = area_x + @divTrunc(area_w - box_w, 2);
            const by = area_y + @divTrunc(area_h - box_h, 4);

            const max_chars: usize = @intCast(@max(4, @divTrunc(box_w - pad_x * 2, cw)));

            try list.append(r.gpa, solid(bx, by, box_w, box_h, pui.bg));
            try r.outline(list, bx, by, box_w, box_h, pui.border);

            var cy = by + pad_y;
            try r.drawText(list, font, ov.title, bx + pad_x, cy, max_chars, pui.title);
            cy += ch + 2;
            if (ov.prompt) |pr| {
                try list.append(r.gpa, solid(bx + 4, cy - 1, box_w - 8, ch + 1, pui.prompt_bg));
                try r.drawText(list, font, pr, bx + pad_x, cy, max_chars, pui.selected_fg);
                cy += ch + 3;
            }
            for (ov.items) |it| {
                if (cy + ch > by + box_h - pad_y) break;
                if (it.selected) {
                    try list.append(r.gpa, solid(bx + 2, cy - 1, box_w - 4, ch + 2, pui.selected_bg));
                }
                const sc_cols: usize = if (it.shortcut.len > 0) @min(it.shortcut.len + 2, max_chars / 2) else 0;
                const lbl_cols = max_chars -| sc_cols;
                try r.drawText(list, font, it.label, bx + pad_x, cy, lbl_cols, if (it.selected) pui.selected_fg else pui.fg);
                if (it.shortcut.len > 0 and sc_cols > 2) {
                    const sx = bx + box_w - pad_x - @as(i32, @intCast(it.shortcut.len)) * cw;
                    try r.drawText(list, font, it.shortcut, sx, cy, it.shortcut.len, pui.dim_fg);
                }
                cy += ch + 2;
            }
            if (ov.footer) |ft| {
                if (cy + ch <= by + box_h) {
                    try r.drawText(list, font, ft, bx + pad_x, cy, max_chars, pui.dim_fg);
                }
            }
        }

        fn drawConfigEditor(
            r: *Renderer,
            list: *std.ArrayList(Quad),
            font: *Font,
            ce: *const ConfigEditorView,
            area_x: i32,
            area_y: i32,
            area_w: i32,
            area_h: i32,
            colors: palette.Palette,
        ) !void {
            const pui = colors.palette_ui;
            const accent = colors.tabs.accent;
            const cw: i32 = @intCast(@max(1, font.cell_w));
            const ch: i32 = @intCast(@max(1, font.cell_h));
            const lay = configEditorLayout(area_x, area_y, area_w, area_h, font.cell_w, font.cell_h);
            const pad_x = cw;
            const pad_y = @max(4, @divTrunc(ch, 3));

            // Panel frame
            try list.append(r.gpa, solid(lay.box.x, lay.box.y, lay.box.w, lay.box.h, pui.bg));
            try r.outline(list, lay.box.x, lay.box.y, lay.box.w, lay.box.h, pui.border);

            // Header + unsaved badge
            const hy = lay.box.y + pad_y;
            try r.drawText(list, font, "Config Editor", lay.box.x + pad_x, hy, 20, pui.title);
            var badge_buf: [32]u8 = undefined;
            const badge = if (ce.modified_count > 0)
                std.fmt.bufPrint(&badge_buf, "* {d} unsaved", .{ce.modified_count}) catch "* unsaved"
            else
                "No changes";
            const badge_x = lay.box.x + lay.box.w - pad_x - @as(i32, @intCast(badge.len)) * cw;
            if (badge_x > lay.box.x + pad_x + 14 * cw) {
                try r.drawText(list, font, badge, badge_x, hy, badge.len, if (ce.modified_count > 0) pui.title else pui.dim_fg);
            }

            // Category tabs
            for (lay.tabs, 0..) |tr, ti| {
                const is_act = ti == ce.active_tab;
                try list.append(r.gpa, solid(tr.x, tr.y, tr.w, tr.h, if (is_act) pui.selected_bg else colors.tabs.bg));
                if (is_act) {
                    try list.append(r.gpa, solid(tr.x, tr.y + tr.h - 2, tr.w, 2, accent));
                }
                if (ti > 0) try list.append(r.gpa, solid(tr.x, tr.y + 2, 1, tr.h - 4, colors.tabs.separator));
                const max_tc: usize = @intCast(@max(1, @divTrunc(tr.w - 4, cw)));
                const tlbl = ce.tabs[ti];
                const tshow = @min(tlbl.len, max_tc);
                const tx = tr.x + @divTrunc(tr.w - @as(i32, @intCast(tshow)) * cw, 2);
                const ty = tr.y + @divTrunc(tr.h - ch, 2);
                try r.drawText(list, font, tlbl, tx, ty, tshow, if (is_act) pui.selected_fg else pui.dim_fg);
            }

            // Rows
            const lbl_x = lay.box.x + pad_x;
            const max_lbl_cols: usize = @intCast(@max(4, @divTrunc(lay.val_x0 - lbl_x - cw, cw)));
            const val_max_cols: usize = @intCast(@max(6, @divTrunc(lay.val_x1 - lay.val_x0 - 8, cw)));
            for (ce.rows, 0..) |row, ri| {
                const ry = lay.list_y + @as(i32, @intCast(ri)) * lay.row_h;
                if (row.selected) {
                    try list.append(r.gpa, solid(lay.box.x + 2, ry, lay.box.w - 4, lay.row_h, pui.selected_bg));
                }
                const ty = ry + @divTrunc(lay.row_h - ch, 2);
                if (row.modified) {
                    try r.drawText(list, font, "*", lbl_x, ty, 1, pui.title);
                }
                try r.drawText(list, font, row.label, lbl_x + cw * 2, ty, max_lbl_cols -| 2, if (row.selected) pui.selected_fg else pui.fg);

                const ctrl_x = lay.val_x0;
                const ctrl_w = lay.val_x1 - lay.val_x0;
                var val_disp_buf: [80]u8 = undefined;
                const val_fg: Rgb = if (row.kind == .toggle)
                    (if (std.mem.eql(u8, row.value, "ON")) colors.table[2] else pui.dim_fg)
                else if (row.editing or row.selected)
                    pui.selected_fg
                else
                    pui.fg;

                const val_disp = switch (row.kind) {
                    .toggle => if (std.mem.eql(u8, row.value, "ON")) "[ ON  ]" else "[ OFF ]",
                    .choice => std.fmt.bufPrint(&val_disp_buf, "< {s} >", .{row.value}) catch row.value,
                    .number => if (row.editing)
                        std.fmt.bufPrint(&val_disp_buf, "{s}_", .{row.value}) catch row.value
                    else
                        std.fmt.bufPrint(&val_disp_buf, "[-] {s} [+]", .{row.value}) catch row.value,
                    .text => if (row.editing)
                        std.fmt.bufPrint(&val_disp_buf, "{s}_", .{row.value}) catch row.value
                    else
                        row.value,
                };

                try list.append(r.gpa, solid(ctrl_x, ry + 1, ctrl_w, lay.row_h - 2, if (row.editing) pui.prompt_bg else colors.tabs.bg));
                if (row.editing) {
                    try r.outline(list, ctrl_x, ry + 1, ctrl_w, lay.row_h - 2, accent);
                }
                const shown = @min(val_disp.len, val_max_cols);
                const vx = ctrl_x + @max(4, @divTrunc(ctrl_w - @as(i32, @intCast(shown)) * cw, 2));
                try r.drawText(list, font, val_disp, vx, ty, shown, val_fg);
            }

            // Status bar
            const st_col: Rgb = if (ce.status_error) colors.table[1] else if (ce.status_ok) colors.table[2] else pui.dim_fg;
            const st_max: usize = @intCast(@max(4, @divTrunc(lay.box.w - pad_x * 2, cw)));
            var st_buf: [128]u8 = undefined;
            const st_text = if (ce.status_text.len > 0)
                ce.status_text
            else if (ce.total_rows > ce.rows.len)
                std.fmt.bufPrint(&st_buf, "Showing {d}-{d} of {d} | Arrows/Click edit  Tab section", .{
                    ce.scroll_top + 1,
                    ce.scroll_top + ce.rows.len,
                    ce.total_rows,
                }) catch ""
            else
                "Arrows/Click edit  Tab section  Backspace revert field";
            try r.drawText(list, font, st_text, lay.box.x + pad_x, lay.status_y + 2, st_max, st_col);

            // Bottom action buttons
            const btn_labels = [4][]const u8{ "Save ^S", "Check ^V", "Revert ^Z", "Cancel Esc" };
            for (lay.btns, 0..) |br, bi| {
                const fill = if (bi == 0 and ce.modified_count > 0) pui.selected_bg else colors.tabs.bg;
                const border = if (bi == 0 and ce.modified_count > 0) accent else colors.tabs.separator;
                try list.append(r.gpa, solid(br.x, br.y, br.w, br.h, fill));
                try r.outline(list, br.x, br.y, br.w, br.h, border);
                const max_bc: usize = @intCast(@max(1, @divTrunc(br.w - 4, cw)));
                const bl = btn_labels[bi];
                const bshow = @min(bl.len, max_bc);
                const bx = br.x + @divTrunc(br.w - @as(i32, @intCast(bshow)) * cw, 2);
                const by = br.y + @divTrunc(br.h - ch, 2);
                try r.drawText(list, font, bl, bx, by, bshow, if (bi == 0 and ce.modified_count > 0) pui.selected_fg else pui.fg);
            }
        }

        fn buildStatusRow(
            r: *Renderer,
            out: *RowCache,
            t: *Terminal,
            font: *Font,
            text: []const u8,
            pad_x: i32,
            py: i32,
            cw: i32,
            ch: i32,
            cols: usize,
        ) !void {
            out.back.clearRetainingCapacity();
            out.front.clearRetainingCapacity();
            try out.back.append(r.gpa, solid(pad_x, py, @as(i32, @intCast(cols)) * cw, ch, t.colors.fg));
            var col: usize = 0;
            var it = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (it.nextCodepoint()) |cp| {
                if (col >= cols) break;
                if (cp > ' ') {
                    const px = pad_x + @as(i32, @intCast(col)) * cw;
                    try r.putGlyph(&out.front, font, cp, .regular, 1, px, py, t.colors.bg);
                }
                col += 1;
            }
        }

        fn buildRow(
            r: *Renderer,
            out: *RowCache,
            t: *Terminal,
            font: *Font,
            f: Frame,
            row: *const core.grid.Row,
            row_id: u64,
            y: usize,
            py: i32,
            cw: i32,
            ch: i32,
            is_cur_row: bool,
            is_vi_row: bool,
            row_has_sel: bool,
            row_has_search: bool,
            row_has_hover: bool,
            cols: usize,
        ) !void {
            out.back.clearRetainingCapacity();
            out.front.clearRetainingCapacity();
            const row_has_hints = f.url_hints.len > 0;
            const end = if (is_cur_row or is_vi_row or row_has_sel or row_has_search or row_has_hover or row_has_hints) cols else @min(row.used, row.cells.len);
            const use_shaping = comptime @hasDecl(Font, "shapeRun");
            var row_shaped: bool = false;
            if (use_shaping) {
                if (font.ligaturesEnabled() and rowNeedsShaping(row, end)) {
                    r.shaped_buf.clearRetainingCapacity();
                    r.run_cps.clearRetainingCapacity();
                    var sx: usize = 0;
                    while (sx < end) {
                        const c0 = row.cellAt(sx);
                        if (c0.cp <= ' ' or c0.flags.tail or c0.flags.wide or boxdraw.isBox(@intCast(c0.cp))) {
                            sx += 1;
                            continue;
                        }
                        const st0: FontStyle = @fromBackingInt(@intCast(@as(u2, @intFromBool(c0.flags.bold)) | @as(u2, @intFromBool(c0.flags.italic)) << 1));
                        const rstart = sx;
                        r.run_cps.clearRetainingCapacity();
                        while (sx < end) {
                            const cc = row.cellAt(sx);
                            const stc: FontStyle = @fromBackingInt(@intCast(@as(u2, @intFromBool(cc.flags.bold)) | @as(u2, @intFromBool(cc.flags.italic)) << 1));
                            if (cc.cp <= ' ' or cc.flags.tail or cc.flags.wide or stc != st0 or boxdraw.isBox(@intCast(cc.cp))) break;
                            r.run_cps.append(r.gpa, @intCast(cc.cp)) catch break;
                            sx += 1;
                        }
                        if (r.run_cps.items.len >= 2 and isLigatureRun(r.run_cps.items)) {
                            if (font.shapeRun(r.run_cps.items, st0, rstart, &r.shaped_buf) catch false) {
                                row_shaped = true;
                            }
                        }
                    }
                }
            }
            var run_x: usize = 0;
            var run_bg = t.colors.bg;
            const cur_thick = std.math.clamp(f.cursor_thickness, 0.01, 1.0);
            const beam_w: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(cw)) * cur_thick))));
            const under_h: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(ch)) * cur_thick))));
            // Fast path for plain rows with no cursor, selection, search, hover, hints, or shaping.
            if (!is_cur_row and !is_vi_row and !row_has_sel and !row_has_search and !row_has_hover and !row_has_hints and !row_shaped) {
                for (0..end) |x| {
                    const cell = row.cellAt(x);
                    const fg_col = if (f.draw_bold_with_bright and cell.flags.bold and cell.fg.kind == .indexed and cell.fg.a < 8)
                        cellmod.Color.indexed(cell.fg.a + 8)
                    else
                        cell.fg;
                    var fg = resolve(&t.colors, fg_col, t.colors.fg);
                    var bg = resolve(&t.colors, cell.bg, t.colors.bg);
                    if (cell.flags.inverse) std.mem.swap(Rgb, &fg, &bg);
                    if (cell.flags.dim) {
                        if (cell.fg.kind == .indexed and cell.fg.a < 8) {
                            fg = t.colors.dim[cell.fg.a] orelse .{ .r = fg.r / 3 * 2, .g = fg.g / 3 * 2, .b = fg.b / 3 * 2 };
                        } else {
                            fg = .{ .r = fg.r / 3 * 2, .g = fg.g / 3 * 2, .b = fg.b / 3 * 2 };
                        }
                    }
                    if (!std.meta.eql(bg, run_bg)) {
                        try r.background(&out.back, t, f, run_x, x, py, cw, ch, run_bg);
                        run_x = x;
                        run_bg = bg;
                    }
                    if (cell.flags.tail or cell.flags.hidden) continue;
                    const px: i32 = f.pad_x + @as(i32, @intCast(x)) * cw;
                    const span: u32 = if (cell.flags.wide) 2 else 1;
                    if (cell.cp > ' ') {
                        const style: FontStyle = @fromBackingInt(@intCast(@as(u2, @intFromBool(cell.flags.bold)) | @as(u2, @intFromBool(cell.flags.italic)) << 1));
                        const is_bd = f.boxdraw_opts.enabled and boxdraw.isBox(@intCast(cell.cp));
                        const gx = if (is_bd) px else px + f.glyph_offset_x;
                        const gy = if (is_bd) py else py + f.glyph_offset_y;
                        const comb: [8]u32 = if (cell.extra != 0) t.extras.get(cell.extra).combining else @splat(0);
                        if (!(cell.extra != 0 and try r.putCluster(&out.front, font, @intCast(cell.cp), comb, style, span, gx, gy, fg))) {
                            try r.putGlyph(&out.front, font, @intCast(cell.cp), style, span, gx, gy, fg);
                            if (cell.extra != 0) for (comb) |m| {
                                if (m == 0) break;
                                if (m != 0x200d and (m < 0xfe00 or m > 0xfe0f)) try r.putGlyph(&out.front, font, @intCast(m), style, span, gx, gy, fg);
                            };
                        }
                    }
                    if (cell.flags.underline != .none or cell.flags.strike or cell.flags.overline or cell.extra != 0) {
                        try r.decorate(&out.front, t, font, cell, px, py, cw * @as(i32, @intCast(span)), fg);
                    }
                }
                try r.background(&out.back, t, f, run_x, end, py, cw, ch, run_bg);
                return;
            }
            for (0..end) |x| {
                const cell = row.cellAt(x);
                const fg_col = if (f.draw_bold_with_bright and cell.flags.bold and cell.fg.kind == .indexed and cell.fg.a < 8)
                    cellmod.Color.indexed(cell.fg.a + 8)
                else
                    cell.fg;
                var fg = resolve(&t.colors, fg_col, t.colors.fg);
                var bg = resolve(&t.colors, cell.bg, t.colors.bg);
                if (cell.flags.inverse) std.mem.swap(Rgb, &fg, &bg);
                if (row_has_search) if (f.search) |s| switch (s.matchAt(row_id, x)) {
                    .none => {},
                    .match => {
                        bg = t.colors.search.match_bg;
                        fg = t.colors.search.match_fg;
                    },
                    .focused => {
                        bg = t.colors.search.focused_bg;
                        fg = t.colors.search.focused_fg;
                    },
                };
                if (row_has_sel) if (f.selection) |s| if (s.contains(row_id, x)) {
                    if (t.colors.selection.fg == null and t.colors.selection.bg == null) {
                        std.mem.swap(Rgb, &fg, &bg);
                    } else {
                        if (t.colors.selection.fg) |sfg| fg = sfg;
                        if (t.colors.selection.bg) |sbg| bg = sbg;
                    }
                };
                if (cell.flags.dim) {
                    if (cell.fg.kind == .indexed and cell.fg.a < 8) {
                        fg = t.colors.dim[cell.fg.a] orelse .{ .r = fg.r / 3 * 2, .g = fg.g / 3 * 2, .b = fg.b / 3 * 2 };
                    } else {
                        fg = .{ .r = fg.r / 3 * 2, .g = fg.g / 3 * 2, .b = fg.b / 3 * 2 };
                    }
                }
                const px: i32 = f.pad_x + @as(i32, @intCast(x)) * cw;

                const is_term_cursor = is_cur_row and y == t.cur.pos.y and x == t.cur.pos.x;
                const is_vi_cursor = is_vi_row and f.vi_cursor != null and f.vi_cursor.?.x == x;
                if (is_vi_cursor) {
                    const col = t.colors.vi_cursor orelse t.colors.cursor orelse palette.hex(0x00ffaa);
                    const w = if (cell.flags.wide) cw * 2 else cw;
                    switch (f.vi_cursor_shape) {
                        .block => {
                            try out.front.append(r.gpa, solid(px, py, w, ch, col));
                            fg = t.colors.vi_cursor_text orelse t.colors.bg;
                        },
                        .beam => try out.front.append(r.gpa, solid(px, py, beam_w, ch, col)),
                        .underline => try out.front.append(r.gpa, solid(px, py + ch - under_h, w, under_h, col)),
                    }
                } else if (is_term_cursor) {
                    const col = t.colors.cursor orelse fg;
                    const w = if (cell.flags.wide) cw * 2 else cw;
                    if (!f.focused and f.unfocused_hollow) {
                        try r.outline(&out.front, px, py, w, ch, col);
                    } else if (f.cursor_on) switch (f.cursor.shape) {
                        .block => {
                            try out.front.append(r.gpa, solid(px, py, w, ch, col));
                            fg = t.colors.cursor_text orelse bg;
                        },
                        .beam => try out.front.append(r.gpa, solid(px, py, beam_w, ch, col)),
                        .underline => try out.front.append(r.gpa, solid(px, py + ch - under_h, w, under_h, col)),
                    };
                }

                // Equal neighbouring backgrounds become one quad.
                if (!std.meta.eql(bg, run_bg)) {
                    try r.background(&out.back, t, f, run_x, x, py, cw, ch, run_bg);
                    run_x = x;
                    run_bg = bg;
                }
                if (cell.flags.tail or cell.flags.hidden) continue;
                const span: u32 = if (cell.flags.wide) 2 else 1;
                if (cell.cp > ' ') {
                    const style: FontStyle = @fromBackingInt(@intCast(@as(u2, @intFromBool(cell.flags.bold)) | @as(u2, @intFromBool(cell.flags.italic)) << 1));
                    const is_bd = f.boxdraw_opts.enabled and boxdraw.isBox(@intCast(cell.cp));
                    const gx = if (is_bd) px else px + f.glyph_offset_x;
                    const gy = if (is_bd) py else py + f.glyph_offset_y;
                    var emitted_shaped = false;
                    if (use_shaping and row_shaped) {
                        for (r.shaped_buf.items) |sg| {
                            if (x == sg.col_start) {
                                const gg = r.shapedGlyph(font, sg.gid, sg.face_hash, style, sg.span);
                                if (gg.w > 0) {
                                    try out.front.append(r.gpa, .{
                                        .x = @intCast(gx + gg.x + sg.x_off),
                                        .y = @intCast(gy + font.baseline + gg.y + sg.y_off),
                                        .w = gg.w,
                                        .h = gg.h,
                                        .u = gg.u,
                                        .v = gg.v,
                                        .kind = if (gg.color) .color_glyph else .glyph,
                                        .color = rgba(fg),
                                    });
                                    emitted_shaped = true;
                                }
                                break;
                            } else if (x > sg.col_start and x < sg.col_start + sg.span) {
                                emitted_shaped = true;
                                break;
                            }
                        }
                    }
                    if (!emitted_shaped) {
                        const comb: [8]u32 = if (cell.extra != 0) t.extras.get(cell.extra).combining else @splat(0);
                        if (!(cell.extra != 0 and try r.putCluster(&out.front, font, @intCast(cell.cp), comb, style, span, gx, gy, fg))) {
                            try r.putGlyph(&out.front, font, @intCast(cell.cp), style, span, gx, gy, fg);
                            if (cell.extra != 0) for (comb) |m| {
                                if (m == 0) break;
                                if (m != 0x200d and (m < 0xfe00 or m > 0xfe0f)) try r.putGlyph(&out.front, font, @intCast(m), style, span, gx, gy, fg);
                            };
                        }
                    }
                }
                if (cell.flags.underline != .none or cell.flags.strike or cell.flags.overline or cell.extra != 0) {
                    try r.decorate(&out.front, t, font, cell, px, py, cw * @as(i32, @intCast(span)), fg);
                }
                if (row_has_hover) if (f.hovered_url) |h| if (h.contains(row_id, x) and cell.flags.underline == .none) {
                    const lh: i32 = @intCast(font.line_h);
                    try out.front.append(r.gpa, solid(px, py + font.underline_y, cw * @as(i32, @intCast(span)), lh, fg));
                };
                if (row_has_hints) {
                    for (f.url_hints) |hint| {
                        if (!hint.span.contains(row_id, x)) continue;
                        if (cell.flags.underline == .none) {
                            const lh: i32 = @intCast(font.line_h);
                            try out.front.append(r.gpa, solid(px, py + font.underline_y, cw * @as(i32, @intCast(span)), lh, palette.hex(0xe3c401)));
                        }
                        if (hint.span.start.row == row_id and hint.span.start.x == x) {
                            try out.front.append(r.gpa, solid(px, py, cw, ch, palette.hex(0xe3c401)));
                            try r.putGlyph(&out.front, font, hint.label, .bold, 1, px, py, palette.hex(0x000000));
                        }
                        break;
                    }
                }
            }
            try r.background(&out.back, t, f, run_x, end, py, cw, ch, run_bg);
        }

        fn solid(x: i32, y: i32, w: i32, h: i32, col: Rgb) Quad {
            return .{ .x = @intCast(x), .y = @intCast(y), .w = @intCast(w), .h = @intCast(h), .color = rgba(col) };
        }

        fn outline(r: *Renderer, list: *std.ArrayList(Quad), x: i32, y: i32, w: i32, h: i32, col: Rgb) !void {
            try list.appendSlice(r.gpa, &.{
                solid(x, y, w, 1, col),
                solid(x, y + h - 1, w, 1, col),
                solid(x, y, 1, h, col),
                solid(x + w - 1, y, 1, h, col),
            });
        }

        fn background(r: *Renderer, list: *std.ArrayList(Quad), t: *Terminal, f: Frame, from: usize, to: usize, py: i32, cw: i32, ch: i32, col: Rgb) !void {
            if (from == to or std.meta.eql(col, t.colors.bg)) return;
            const x: i32 = f.pad_x + @as(i32, @intCast(from)) * cw;
            try list.append(r.gpa, solid(x, py, @as(i32, @intCast(to - from)) * cw, ch, col));
        }

        fn putGlyph(r: *Renderer, list: *std.ArrayList(Quad), font: *Font, cp: u21, style: FontStyle, span: u32, px: i32, py: i32, col: Rgb) !void {
            const g = r.glyph(font, cp, style, span);
            if (g.w == 0) return;
            try list.append(r.gpa, .{
                .x = @intCast(px + g.x),
                .y = @intCast(py + font.baseline + g.y),
                .w = g.w,
                .h = g.h,
                .u = g.u,
                .v = g.v,
                .kind = if (g.color) .color_glyph else .glyph,
                .color = rgba(col),
            });
        }

        fn decorate(r: *Renderer, list: *std.ArrayList(Quad), t: *Terminal, font: *Font, cell: cellmod.Cell, px: i32, py: i32, w: i32, fg: Rgb) !void {
            const fl = cell.flags;
            const extra = if (cell.extra != 0) t.extras.get(cell.extra) else cellmod.Extra{};
            const lh: i32 = @intCast(font.line_h);
            const uy = py + font.underline_y;
            const col = resolve(&t.colors, extra.underline_color, fg);
            const period: u16 = @intCast(font.cell_w);
            switch (fl.underline) {
                .none => if (extra.link != 0) {
                    var q = solid(px, uy, w, lh, fg);
                    q.kind = .dashed;
                    q.period = @max(2, period / 4);
                    try list.append(r.gpa, q);
                },
                .double => {
                    try list.append(r.gpa, solid(px, uy, w, lh, col));
                    try list.append(r.gpa, solid(px, uy - lh * 2, w, lh, col));
                },
                .curly => {
                    const h = @max(4, lh * 4);
                    var q = solid(px, py + @as(i32, @intCast(font.cell_h)) - h, w, h, col);
                    q.kind = .curly;
                    q.period = period;
                    try list.append(r.gpa, q);
                },
                .dotted, .dashed => {
                    var q = solid(px, uy, w, lh, col);
                    q.kind = .dashed;
                    q.period = if (fl.underline == .dotted) @intCast(lh * 2) else @max(2, period / 2);
                    try list.append(r.gpa, q);
                },
                else => try list.append(r.gpa, solid(px, uy, w, lh, col)),
            }
            if (fl.strike) try list.append(r.gpa, solid(px, py + font.strike_y, w, lh, fg));
            if (fl.overline) try list.append(r.gpa, solid(px, py, w, lh, fg));
        }
    };
}

test "incremental row cache, box drawing, vi cursor, and search overlays" {
    const MockGpu = struct {
        width: u32 = 800,
        height: u32 = 600,
        pub fn upload(_: *@This(), _: u32, _: u32, _: u32, _: u32, _: []const u8) void {}
        pub fn present(_: *@This(), _: Rgb, _: []const Quad, _: []const Quad) !void {}
        pub fn resize(_: *@This(), _: u32, _: u32) !void {}
    };
    const MockFont = struct {
        cell_w: u32 = 8,
        cell_h: u32 = 16,
        baseline: i32 = 12,
        underline_y: i32 = 14,
        strike_y: i32 = 8,
        line_h: u32 = 1,
        pixels: [8 * 16 * 3]u8 = @splat(255),
        fill_atlas: bool = false,
        font_calls: usize = 0,
        pub fn rasterize(self: *@This(), _: u21, _: FontStyle, _: u32) !?Bitmap {
            self.font_calls += 1;
            if (self.fill_atlas) return .{ .x = 0, .y = -8, .w = atlas_size, .h = atlas_size, .data = self.pixels[0..] };
            return .{ .x = 0, .y = -8, .w = 6, .h = 10, .data = self.pixels[0 .. 6 * 10 * 3] };
        }
    };
    const R = RendererFor(MockGpu, MockFont);

    const expectSame = struct {
        fn f(gpa: std.mem.Allocator, cached: *R, t: *Terminal, font: *MockFont, frame: Frame) !void {
            try cached.build(t, font, frame);
            var fresh: R = .{ .gpa = gpa, .gpu = .{} };
            defer fresh.deinit();
            fresh.ascii = cached.ascii;
            fresh.glyphs = try cached.glyphs.clone(gpa);
            fresh.shelf_x = cached.shelf_x;
            fresh.shelf_y = cached.shelf_y;
            fresh.shelf_h = cached.shelf_h;
            try fresh.build(t, font, frame);
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(fresh.back.items), std.mem.sliceAsBytes(cached.back.items));
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(fresh.front.items), std.mem.sliceAsBytes(cached.front.items));
        }
    }.f;

    const gpa = std.testing.allocator;
    var t = try Terminal.init(gpa, 16, 6, 50);
    defer t.deinit();
    var p: core.parser.Parser = .{ .gpa = gpa };
    defer p.deinit();
    var font: MockFont = .{};
    var r: R = .{ .gpa = gpa, .gpu = .{} };
    defer r.deinit();

    var frame: Frame = .{
        .offset = 0,
        .focused = true,
        .cursor = .{ .shape = .block, .blink = true },
        .cursor_on = true,
        .unfocused_hollow = true,
        .selection = null,
        .pad_x = 4,
        .pad_y = 6,
    };

    // Initial build with box drawing (must NOT call font.rasterize for ┌ ─ ┐ █)
    p.feed(&t, "┌─┐█\r\nline1\r\n\x1b[41mline2\x1b[0m\r\nline3\r\nline4\r\nline5");
    try expectSame(gpa, &r, &t, &font, frame);
    try std.testing.expectEqual(@as(usize, 6), r.rebuilt_rows);
    const after_box_calls = font.font_calls;
    p.feed(&t, "\x1b[1;1H│═┼░▓");
    try expectSame(gpa, &r, &t, &font, frame);
    try std.testing.expectEqual(after_box_calls, font.font_calls);

    // Powerline symbols (U+E0B0..U+E0BF) must be drawn by boxdraw, not font.rasterize
    p.feed(&t, "\x1b[1;1H\u{e0b0}\u{e0b2}\u{e0b4}\u{e0b6}");
    try expectSame(gpa, &r, &t, &font, frame);
    try std.testing.expectEqual(after_box_calls, font.font_calls);

    // Progress bar, preedit, and overlay render cleanly without cache mismatch
    frame.progress = .{ .state = .normal, .value = 50 };
    frame.preedit = "abc";
    const ov_items = [_]OverlayItem{.{ .label = "Test Cmd", .shortcut = "Ctrl+T", .selected = true }};
    const ov: Overlay = .{ .title = "Palette", .prompt = "> te", .items = &ov_items, .footer = "Enter" };
    frame.overlay = &ov;
    frame.overlay_gen = 1;
    try expectSame(gpa, &r, &t, &font, frame);
    frame.progress = .{};
    frame.preedit = null;
    frame.overlay = null;
    frame.overlay_gen = 2;
    try expectSame(gpa, &r, &t, &font, frame);

    // Multi-pane + tab bar
    r.beginMulti();
    try r.addPane(&t, &font, frame, 0, 24, 400, 300, true);
    try r.addTabBar(&font, &.{
        .{ .title = "tab1", .active = true },
        .{ .title = "tab2", .active = false, .zoomed = true },
    }, 800, 24, t.colors);
    try std.testing.expect(r.front.items.len > 0);
    r.cache_valid = false;
    try expectSame(gpa, &r, &t, &font, frame);

    // No changes -> 0 rebuilt rows
    try expectSame(gpa, &r, &t, &font, frame);
    try std.testing.expectEqual(@as(usize, 0), r.rebuilt_rows);

    // Single char edit -> 1 rebuilt row
    p.feed(&t, "!");
    try expectSame(gpa, &r, &t, &font, frame);
    try std.testing.expectEqual(@as(usize, 1), r.rebuilt_rows);

    // Cursor blink -> 1 rebuilt row
    frame.cursor_on = false;
    try expectSame(gpa, &r, &t, &font, frame);
    try std.testing.expectEqual(@as(usize, 1), r.rebuilt_rows);

    // Cursor move -> 2 rebuilt rows
    frame.cursor_on = true;
    p.feed(&t, "\x1b[2;3H");
    try expectSame(gpa, &r, &t, &font, frame);
    try std.testing.expectEqual(@as(usize, 2), r.rebuilt_rows);

    // Full-screen scroll & history scrollback
    p.feed(&t, "\x1b[6;1H\r\nscrolled6");
    try expectSame(gpa, &r, &t, &font, frame);
    try std.testing.expect(r.rebuilt_rows <= 2);
    frame.offset = 1;
    try expectSame(gpa, &r, &t, &font, frame);
    frame.offset = 0;
    try expectSame(gpa, &r, &t, &font, frame);

    // Vi cursor & status bar overlay
    frame.vi_cursor = .{ .row = t.main.evicted + 1, .x = 2 };
    frame.status_bar = "VI 1:2";
    try expectSame(gpa, &r, &t, &font, frame);
    frame.vi_cursor = null;
    frame.status_bar = null;
    try expectSame(gpa, &r, &t, &font, frame);

    // Search highlights
    var s: Search = .{};
    defer s.deinit(gpa);
    try s.setQuery(gpa, "line");
    s.update(gpa, &t.main, t.main.evicted + t.main.len);
    frame.search = &s;
    frame.status_bar = "/line [4]";
    try expectSame(gpa, &r, &t, &font, frame);
    frame.search = null;
    frame.status_bar = null;
    try expectSame(gpa, &r, &t, &font, frame);

    // Hovered URL underline & URL hints badge
    frame.hovered_url = .{ .start = .{ .row = t.main.evicted + 1, .x = 0 }, .end = .{ .row = t.main.evicted + 2, .x = 3 } };
    try expectSame(gpa, &r, &t, &font, frame);
    frame.hovered_url = null;
    try expectSame(gpa, &r, &t, &font, frame);

    const hints = [_]UrlHint{
        .{ .label = 'a', .span = .{ .start = .{ .row = t.main.evicted + 1, .x = 0 }, .end = .{ .row = t.main.evicted + 1, .x = 4 } } },
    };
    frame.url_hints = &hints;
    frame.hints_gen = 1;
    try expectSame(gpa, &r, &t, &font, frame);
    frame.url_hints = &.{};
    frame.hints_gen = 2;
    try expectSame(gpa, &r, &t, &font, frame);

    // Selection start, extend, clear
    const first_id = t.main.evicted;
    frame.selection = Selection.init(&t.main, .simple, .{ .row = first_id, .x = 0 }, core.selection.default_separators);
    frame.selection.?.update(&t.main, .{ .row = first_id + 3, .x = 12 }, core.selection.default_separators);
    try expectSame(gpa, &r, &t, &font, frame);
    frame.selection = null;
    try expectSame(gpa, &r, &t, &font, frame);

    // Palette change, alt-screen, resize, atlas_full
    p.feed(&t, "\x1b]11;#112233\x07");
    try expectSame(gpa, &r, &t, &font, frame);
    p.feed(&t, "\x1b[?1049h\x1b[Halt");
    try expectSame(gpa, &r, &t, &font, frame);
    p.feed(&t, "\x1b[?1049l");
    try expectSame(gpa, &r, &t, &font, frame);
    try t.resize(20, 8);
    try expectSame(gpa, &r, &t, &font, frame);
    font.fill_atlas = true;
    p.feed(&t, "~");
    try r.build(&t, &font, frame);
    try std.testing.expect(r.atlas_full);
    try std.testing.expect(!r.cache_valid);
    font.fill_atlas = false;
    r.clearAtlas();
    try expectSame(gpa, &r, &t, &font, frame);
}

test "selection colors and dark/light theme UI colors" {
    const MockGpu = struct {
        width: u32 = 320,
        height: u32 = 200,
        pub fn upload(_: *@This(), _: u32, _: u32, _: u32, _: u32, _: []const u8) void {}
        pub fn present(_: *@This(), _: Rgb, _: []const Quad, _: []const Quad) !void {}
        pub fn resize(_: *@This(), _: u32, _: u32) !void {}
    };
    const MockFont = struct {
        cell_w: u32 = 8,
        cell_h: u32 = 16,
        baseline: i32 = 12,
        underline_y: i32 = 14,
        strike_y: i32 = 8,
        line_h: u32 = 1,
        pixels: [8 * 16 * 3]u8 = @splat(255),
        pub fn rasterize(self: *@This(), _: u21, _: FontStyle, _: u32) !?Bitmap {
            return .{ .x = 0, .y = -8, .w = 6, .h = 10, .data = self.pixels[0 .. 6 * 10 * 3] };
        }
    };
    const R = RendererFor(MockGpu, MockFont);
    const gpa = std.testing.allocator;
    var t = try Terminal.init(gpa, 10, 3, 10);
    defer t.deinit();
    var p: core.parser.Parser = .{ .gpa = gpa };
    defer p.deinit();
    p.feed(&t, "hello");
    var font: MockFont = .{};
    var r: R = .{ .gpa = gpa, .gpu = .{} };
    defer r.deinit();

    const row0 = t.main.evicted;
    var sel = Selection.init(&t.main, .simple, .{ .row = row0, .x = 0 }, core.selection.default_separators);
    sel.update(&t.main, .{ .row = row0, .x = 2 }, core.selection.default_separators);
    var frame: Frame = .{
        .offset = 0,
        .focused = false,
        .cursor = .{},
        .cursor_on = false,
        .unfocused_hollow = false,
        .selection = sel,
        .pad_x = 0,
        .pad_y = 0,
    };

    // 1. Default unset selection colors invert fg/bg.
    try r.build(&t, &font, frame);
    try std.testing.expectEqual(@as(usize, 1), r.back.items.len);
    try std.testing.expectEqual([4]u8{ t.colors.fg.r, t.colors.fg.g, t.colors.fg.b, 255 }, r.back.items[0].color);
    try std.testing.expectEqual([4]u8{ t.colors.bg.r, t.colors.bg.g, t.colors.bg.b, 255 }, r.front.items[0].color);

    // 2. Explicit selection colors (foot-style white text on green bg).
    t.colors.selection = .{ .fg = palette.hex(0xffffff), .bg = palette.hex(0x008000) };
    t.palette_gen +%= 1;
    try r.build(&t, &font, frame);
    try std.testing.expectEqual(@as(usize, 1), r.back.items.len);
    try std.testing.expectEqual([4]u8{ 0x00, 0x80, 0x00, 255 }, r.back.items[0].color);
    try std.testing.expectEqual([4]u8{ 0xff, 0xff, 0xff, 255 }, r.front.items[0].color);

    // 3. Partial selection colors: only bg overridden keeps original cell fg.
    t.colors.selection = .{ .fg = null, .bg = palette.hex(0x112233) };
    t.palette_gen +%= 1;
    try r.build(&t, &font, frame);
    try std.testing.expectEqual([4]u8{ 0x11, 0x22, 0x33, 255 }, r.back.items[0].color);
    try std.testing.expectEqual([4]u8{ t.colors.fg.r, t.colors.fg.g, t.colors.fg.b, 255 }, r.front.items[0].color);

    // 4. Search, pane borders, tab bar, and overlay honor theme colors.
    const light = palette.lightDefault();
    t.colors = light;
    t.palette_gen +%= 1;
    frame.selection = null;
    var s: Search = .{};
    defer s.deinit(gpa);
    try s.setQuery(gpa, "el");
    s.update(gpa, &t.main, row0 + 1);
    frame.search = &s;
    try r.build(&t, &font, frame);
    try std.testing.expectEqual([4]u8{ light.search.focused_bg.r, light.search.focused_bg.g, light.search.focused_bg.b, 255 }, r.back.items[0].color);
    try std.testing.expectEqual([4]u8{ light.search.focused_fg.r, light.search.focused_fg.g, light.search.focused_fg.b, 255 }, r.front.items[1].color);

    frame.search = null;
    r.beginMulti();
    try r.addPane(&t, &font, frame, 0, 20, 160, 100, true);
    var saw_inactive_border = false;
    for (r.overlay.items) |q| {
        if (q.kind == .solid and std.meta.eql(q.color, [4]u8{ light.pane.inactive_border.r, light.pane.inactive_border.g, light.pane.inactive_border.b, 255 })) {
            saw_inactive_border = true;
        }
    }
    try std.testing.expect(saw_inactive_border);

    r.beginMulti();
    try r.addTabBar(&font, &.{
        .{ .title = "a", .active = true, .pinned = true },
    }, 320, 20, light);
    try std.testing.expectEqual([4]u8{ light.tabs.bg.r, light.tabs.bg.g, light.tabs.bg.b, 255 }, r.overlay.items[0].color);
    var saw_pin_bar = false;
    for (r.overlay.items) |q| {
        if (q.kind == .solid and q.y == 0 and q.h == 2 and std.meta.eql(q.color, [4]u8{ light.tabs.accent.r, light.tabs.accent.g, light.tabs.accent.b, 255 })) {
            saw_pin_bar = true;
        }
    }
    try std.testing.expect(saw_pin_bar);

    r.beginMulti();
    const ov_items = [_]OverlayItem{.{ .label = "Item", .shortcut = "Ctrl+X", .selected = true }};
    const ov: Overlay = .{ .title = "Title", .prompt = "> ", .items = &ov_items, .footer = "Hint" };
    frame.overlay = &ov;
    frame.overlay_gen = 1;
    try r.build(&t, &font, frame);
    var saw_palette_bg = false;
    for (r.overlay.items) |q| {
        if (q.kind == .solid and std.meta.eql(q.color, [4]u8{ light.palette_ui.bg.r, light.palette_ui.bg.g, light.palette_ui.bg.b, 255 })) {
            saw_palette_bg = true;
        }
    }
    try std.testing.expect(saw_palette_bg);
}

test "configEditorLayout hit-testing and drawConfigEditor quads" {
    const MockGpu = struct {
        width: u32 = 800,
        height: u32 = 600,
        pub fn upload(_: *@This(), _: u32, _: u32, _: u32, _: u32, _: []const u8) void {}
        pub fn present(_: *@This(), _: Rgb, _: []const Quad, _: []const Quad) !void {}
        pub fn resize(_: *@This(), _: u32, _: u32) !void {}
    };
    const MockFont = struct {
        cell_w: u32 = 9,
        cell_h: u32 = 18,
        baseline: i32 = 14,
        underline_y: i32 = 16,
        strike_y: i32 = 9,
        line_h: u32 = 1,
        pixels: [9 * 18 * 3]u8 = @splat(255),
        pub fn rasterize(self: *@This(), _: u21, _: FontStyle, _: u32) !?Bitmap {
            return .{ .x = 0, .y = -10, .w = 6, .h = 12, .data = self.pixels[0 .. 6 * 12 * 3] };
        }
    };
    const lay = configEditorLayout(0, 0, 800, 600, 9, 18);
    try std.testing.expect(lay.box.contains(lay.tabs[0].x + 2, lay.tabs[0].y + 2));
    try std.testing.expect(lay.box.contains(lay.btns[0].x + 2, lay.btns[0].y + 2));
    try std.testing.expect(!lay.btns[0].contains(lay.btns[3].x + 2, lay.btns[3].y + 2));
    try std.testing.expect(lay.vis_rows >= 3 and lay.vis_rows <= 10);

    const R = RendererFor(MockGpu, MockFont);
    const gpa = std.testing.allocator;
    var t = try Terminal.init(gpa, 40, 12, 10);
    defer t.deinit();
    var font: MockFont = .{};
    var r: R = .{ .gpa = gpa, .gpu = .{} };
    defer r.deinit();

    const rows = [_]ConfigEditorRow{
        .{ .label = "Opacity", .value = "0.90", .kind = .number, .selected = true, .modified = true },
        .{ .label = "Blur", .value = "ON", .kind = .toggle },
        .{ .label = "Theme", .value = "tokyo-night", .kind = .choice },
        .{ .label = "Font Family", .value = "monospace", .kind = .text, .editing = true },
    };
    const view: ConfigEditorView = .{
        .tabs = .{ "Appearance", "Font", "Cursor", "Mux & UI", "Modules" },
        .active_tab = 0,
        .rows = &rows,
        .scroll_top = 0,
        .total_rows = rows.len,
        .modified_count = 1,
        .status_text = "Valid (1 change)",
        .status_ok = true,
        .editing_text = true,
    };
    const frame: Frame = .{
        .offset = 0,
        .focused = true,
        .cursor = .{},
        .cursor_on = false,
        .unfocused_hollow = false,
        .selection = null,
        .pad_x = 0,
        .pad_y = 0,
        .config_editor = &view,
    };
    try r.build(&t, &font, frame);
    try std.testing.expect(r.overlay.items.len > 20);
}

test "alacritty render options: bright bold, dim palette, cursor text, thickness, vi shape, glyph offset" {
    const MockGpu = struct {
        width: u32 = 320,
        height: u32 = 160,
        pub fn upload(_: *@This(), _: u32, _: u32, _: u32, _: u32, _: []const u8) void {}
        pub fn present(_: *@This(), _: Rgb, _: []const Quad, _: []const Quad) !void {}
        pub fn resize(_: *@This(), _: u32, _: u32) !void {}
    };
    const MockFont = struct {
        cell_w: u32 = 10,
        cell_h: u32 = 20,
        baseline: i32 = 15,
        underline_y: i32 = 17,
        strike_y: i32 = 10,
        line_h: u32 = 1,
        pixels: [10 * 20 * 3]u8 = @splat(255),
        pub fn rasterize(self: *@This(), _: u21, _: FontStyle, _: u32) !?Bitmap {
            return .{ .x = 0, .y = -10, .w = 6, .h = 10, .data = self.pixels[0 .. 6 * 10 * 3] };
        }
    };
    const R = RendererFor(MockGpu, MockFont);
    const gpa = std.testing.allocator;
    var t = try Terminal.init(gpa, 16, 4, 0);
    defer t.deinit();
    t.colors.table[1] = palette.hex(0xaa0000);
    t.colors.table[9] = palette.hex(0xff5555);
    t.colors.dim[1] = palette.hex(0x440000);
    t.colors.cursor = palette.hex(0x112233);
    t.colors.cursor_text = palette.hex(0xfefefe);
    t.colors.vi_cursor = palette.hex(0x00cc88);
    t.colors.vi_cursor_text = palette.hex(0x010203);

    t.main.row(0).cells[0] = .{ .cp = 'B', .fg = cellmod.Color.indexed(1), .flags = .{ .bold = true } };
    t.main.row(0).cells[1] = .{ .cp = 'D', .fg = cellmod.Color.indexed(1), .flags = .{ .dim = true } };
    t.main.row(0).touch(2);
    t.cur.pos = .{ .x = 0, .y = 0 };

    var font: MockFont = .{};
    var r: R = .{ .gpa = gpa, .gpu = .{} };
    defer r.deinit();

    // 1. draw_bold_with_bright + cursor_text + glyph_offset
    try r.build(&t, &font, .{
        .offset = 0,
        .focused = true,
        .cursor = .{ .shape = .block },
        .cursor_on = true,
        .unfocused_hollow = false,
        .selection = null,
        .pad_x = 0,
        .pad_y = 0,
        .draw_bold_with_bright = true,
        .glyph_offset_x = 2,
        .glyph_offset_y = -1,
    });
    var saw_cur_text = false;
    var saw_dim_red = false;
    var saw_offset_glyph = false;
    for (r.front.items) |q| {
        if (q.kind == .glyph and q.color[0] == 0xfe and q.color[1] == 0xfe and q.color[2] == 0xfe) {
            saw_cur_text = true;
            if (q.x == 2 and q.y == 4) saw_offset_glyph = true; // baseline 15 + y(-10) + offset(-1) = 4
        }
        if (q.kind == .glyph and q.color[0] == 0x44 and q.color[1] == 0x00 and q.color[2] == 0x00) {
            saw_dim_red = true;
        }
    }
    try std.testing.expect(saw_cur_text);
    try std.testing.expect(saw_dim_red);
    try std.testing.expect(saw_offset_glyph);

    // 2. Beam cursor thickness = 0.4 on cell_w=10 -> width 4; bold bright red at col 0
    try r.build(&t, &font, .{
        .offset = 0,
        .focused = true,
        .cursor = .{ .shape = .beam },
        .cursor_on = true,
        .unfocused_hollow = false,
        .selection = null,
        .pad_x = 0,
        .pad_y = 0,
        .draw_bold_with_bright = true,
        .cursor_thickness = 0.4,
    });
    var saw_beam4 = false;
    var saw_bright_red = false;
    for (r.front.items) |q| {
        if (q.kind == .solid and q.w == 4 and q.h == 20 and q.color[0] == 0x11) saw_beam4 = true;
        if (q.kind == .glyph and q.color[0] == 0xff and q.color[1] == 0x55 and q.color[2] == 0x55) saw_bright_red = true;
    }
    try std.testing.expect(saw_beam4);
    try std.testing.expect(saw_bright_red);

    // 3. Vi cursor underline shape + custom vi_cursor color
    try r.build(&t, &font, .{
        .offset = 0,
        .focused = true,
        .cursor = .{ .shape = .block },
        .cursor_on = true,
        .unfocused_hollow = false,
        .selection = null,
        .pad_x = 0,
        .pad_y = 0,
        .vi_cursor = .{ .row = 0, .x = 1 },
        .vi_cursor_shape = .underline,
        .cursor_thickness = 0.25, // 20 * 0.25 = 5
    });
    var saw_vi_under = false;
    for (r.front.items) |q| {
        if (q.kind == .solid and q.x == 10 and q.h == 5 and q.y == 15 and q.color[0] == 0x00 and q.color[1] == 0xcc and q.color[2] == 0x88) {
            saw_vi_under = true;
        }
    }
    try std.testing.expect(saw_vi_under);
}

test "scrollbar geometry, offset mapping, and unfocused split dimming" {
    // Auto-hidden when no history
    try std.testing.expect(scrollbarGeom(0, 0, 400, 200, 6, 0, 10, 0, false, true, 24) == null);
    // Hidden on alt screen
    try std.testing.expect(scrollbarGeom(0, 0, 400, 200, 6, 100, 10, 0, true, false, 24) == null);
    // Bottom at offset=0, top at offset=history
    const g_bot = scrollbarGeom(0, 0, 400, 200, 6, 90, 10, 0, false, true, 24).?;
    const g_top = scrollbarGeom(0, 0, 400, 200, 6, 90, 10, 90, false, true, 24).?;
    try std.testing.expectEqual(@as(i32, 394), g_bot.track.x);
    try std.testing.expectEqual(@as(i32, 200), g_bot.thumb.y + g_bot.thumb.h);
    try std.testing.expectEqual(@as(i32, 0), g_top.thumb.y);
    try std.testing.expectEqual(@as(usize, 0), scrollbarOffsetForY(g_bot, g_bot.thumb.y + @divTrunc(g_bot.thumb.h, 2), 90));
    try std.testing.expectEqual(@as(usize, 90), scrollbarOffsetForY(g_top, g_top.thumb.y + @divTrunc(g_top.thumb.h, 2), 90));

    // Dimming quad emitted only when draw_border && !focused && dim_opacity < 1.0
    const MockGpu = struct {
        width: u32 = 320,
        height: u32 = 200,
        pub fn upload(_: *@This(), _: u32, _: u32, _: u32, _: u32, _: []const u8) void {}
        pub fn present(_: *@This(), _: Rgb, _: []const Quad, _: []const Quad) !void {}
        pub fn resize(_: *@This(), _: u32, _: u32) !void {}
    };
    const MockFont = struct {
        cell_w: u32 = 8,
        cell_h: u32 = 16,
        baseline: i32 = 12,
        underline_y: i32 = 14,
        strike_y: i32 = 8,
        line_h: u32 = 1,
        pub fn rasterize(_: *@This(), _: u21, _: FontStyle, _: u32) !?Bitmap {
            return null;
        }
    };
    const R = RendererFor(MockGpu, MockFont);
    const gpa = std.testing.allocator;
    var t = try Terminal.init(gpa, 10, 4, 20);
    defer t.deinit();
    var font: MockFont = .{};
    var r: R = .{ .gpa = gpa, .gpu = .{} };
    defer r.deinit();

    var fr: Frame = .{
        .offset = 0,
        .focused = false,
        .cursor = .{},
        .cursor_on = false,
        .unfocused_hollow = false,
        .selection = null,
        .pad_x = 0,
        .pad_y = 0,
        .scrollbar = true,
        .scrollbar_auto_hide = false,
        .dim_opacity = 0.6,
    };
    r.beginMulti();
    try r.addPane(&t, &font, fr, 0, 0, 160, 100, true);
    var found_dim = false;
    for (r.overlay.items) |q| {
        if (q.kind == .solid and q.w == 160 and q.h == 100 and q.color[3] > 0 and q.color[3] < 255) {
            found_dim = true;
            break;
        }
    }
    try std.testing.expect(found_dim);

    // Focused pane does not emit dim overlay
    fr.focused = true;
    r.beginMulti();
    try r.addPane(&t, &font, fr, 0, 0, 160, 100, true);
    found_dim = false;
    for (r.overlay.items) |q| {
        if (q.kind == .solid and q.w == 160 and q.h == 100 and q.color[3] > 0 and q.color[3] < 255) {
            found_dim = true;
            break;
        }
    }
    try std.testing.expect(!found_dim);
}

test "clipDrawImage crops source rect proportionally and drops out-of-bounds images" {
    const base: DrawImage = .{
        .id = 1,
        .gen = 1,
        .dst_x = 10,
        .dst_y = 20,
        .dst_w = 100,
        .dst_h = 80,
        .src_x = 0,
        .src_y = 0,
        .src_w = 100,
        .src_h = 80,
        .img_w = 100,
        .img_h = 80,
        .rgba = &.{},
        .z_index = 0,
    };
    // Fully inside
    const inside = clipDrawImage(base, 0, 0, 200, 200).?;
    try std.testing.expectEqual(@as(i32, 10), inside.dst_x);
    try std.testing.expectEqual(@as(i32, 100), inside.dst_w);
    try std.testing.expectEqual(@as(u32, 0), inside.src_x);
    try std.testing.expectEqual(@as(u32, 100), inside.src_w);

    // Partial right/bottom clip
    const rb = clipDrawImage(base, 0, 0, 60, 60).?;
    try std.testing.expectEqual(@as(i32, 10), rb.dst_x);
    try std.testing.expectEqual(@as(i32, 50), rb.dst_w);
    try std.testing.expectEqual(@as(i32, 20), rb.dst_y);
    try std.testing.expectEqual(@as(i32, 40), rb.dst_h);
    try std.testing.expectEqual(@as(u32, 50), rb.src_w);
    try std.testing.expectEqual(@as(u32, 40), rb.src_h);

    // Partial left/top clip
    const lt = clipDrawImage(base, 35, 40, 200, 200).?;
    try std.testing.expectEqual(@as(i32, 35), lt.dst_x);
    try std.testing.expectEqual(@as(i32, 75), lt.dst_w);
    try std.testing.expectEqual(@as(u32, 25), lt.src_x);
    try std.testing.expectEqual(@as(u32, 75), lt.src_w);
    try std.testing.expectEqual(@as(u32, 20), lt.src_y);
    try std.testing.expectEqual(@as(u32, 60), lt.src_h);

    // Completely outside
    try std.testing.expect(clipDrawImage(base, 200, 200, 50, 50) == null);
    try std.testing.expect(clipDrawImage(base, 0, 0, 10, 100) == null);
}

test "putCluster emits a single color_glyph quad and caches it" {
    const FakeGpu = struct {
        width: u32 = 160,
        height: u32 = 80,
        uploads: usize = 0,
        pub fn upload(self: *@This(), _: u32, _: u32, _: u32, _: u32, _: []const u8) void {
            self.uploads += 1;
        }
        pub fn present(_: *@This(), _: Rgb, _: []const Quad, _: []const Quad) !void {}
        pub fn resize(_: *@This(), _: u32, _: u32) !void {}
    };
    const FakeFont = struct {
        cell_w: u32 = 8,
        cell_h: u32 = 16,
        baseline: i32 = 12,
        underline_y: i32 = 14,
        strike_y: i32 = 8,
        line_h: u32 = 1,
        cluster_calls: usize = 0,
        px: [4]u8 = .{ 255, 128, 0, 255 },
        pub fn rasterize(_: *@This(), _: u21, _: FontStyle, _: u32) !?Bitmap {
            return null;
        }
        pub fn rasterizeCluster(self: *@This(), cps: []const u21, _: FontStyle, _: u32) !?Bitmap {
            self.cluster_calls += 1;
            if (cps.len == 3 and cps[1] == 0x200D) {
                return .{ .x = 0, .y = -12, .w = 1, .h = 1, .color = true, .data = &self.px };
            }
            return null;
        }
    };
    const gpa = std.testing.allocator;
    var r: RendererFor(FakeGpu, FakeFont) = .{ .gpa = gpa, .gpu = .{} };
    defer r.deinit();
    var font: FakeFont = .{};
    var comb: [8]u32 = @splat(0);
    comb[0] = 0x200D;
    comb[1] = 0x1F4BB;
    var list: std.ArrayList(Quad) = .empty;
    defer list.deinit(gpa);
    try std.testing.expect(try r.putCluster(&list, &font, 0x1F469, comb, .regular, 2, 0, 0, palette.hex(0xffffff)));
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqual(Kind.color_glyph, list.items[0].kind);
    try std.testing.expectEqual(@as(usize, 1), font.cluster_calls);
    // Second call must hit cache.
    try std.testing.expect(try r.putCluster(&list, &font, 0x1F469, comb, .regular, 2, 16, 0, palette.hex(0xffffff)));
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqual(@as(usize, 1), font.cluster_calls);
}
