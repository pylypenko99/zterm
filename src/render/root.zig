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
const Rgb = palette.Rgb;

pub const atlas_size = 2048;

pub const FontStyle = enum(u2) { regular, bold, italic, bold_italic };

pub const Bitmap = struct {
    /// Offset from the pen position on the baseline.
    x: i32,
    y: i32,
    w: u32,
    h: u32,
    /// RGB subpixel coverage, 3 bytes per pixel. Valid until the next call.
    data: []const u8,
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
pub const Kind = enum(u16) { solid, glyph, curly, dashed };

const Glyph = struct { x: i16 = 0, y: i16 = 0, w: u16 = 0, h: u16 = 0, u: u16 = 0, v: u16 = 0 };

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
    status_bar: ?[]const u8 = null,
};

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
        shelf_x: u32 = 0,
        shelf_y: u32 = 0,
        shelf_h: u32 = 0,
        atlas_full: bool = false,
        rgba_buf: std.ArrayList(u8) = .empty,
        box_buf: std.ArrayList(u8) = .empty,
        back: std.ArrayList(Quad) = .empty,
        front: std.ArrayList(Quad) = .empty,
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
        last_status_hash: u64 = 0,
        last_has_status: bool = false,
        last_colors: palette.Palette = .{},
        /// Number of rows rebuilt during the most recent `build` call.
        rebuilt_rows: usize = 0,

        pub fn deinit(r: *Renderer) void {
            for (r.rows.items) |*c| c.deinit(r.gpa);
            r.rows.deinit(r.gpa);
            r.glyphs.deinit(r.gpa);
            r.rgba_buf.deinit(r.gpa);
            r.box_buf.deinit(r.gpa);
            r.back.deinit(r.gpa);
            r.front.deinit(r.gpa);
        }

        /// Submits the quads made by `build`. Needs no terminal lock.
        pub fn present(r: *Renderer, bg: Rgb) !void {
            try r.gpu.present(bg, r.back.items, r.front.items);
        }

        /// Forgets all glyphs, for example after a font size change.
        pub fn clearAtlas(r: *Renderer) void {
            r.ascii = @splat(@splat(null));
            r.glyphs.clearRetainingCapacity();
            r.shelf_x = 0;
            r.shelf_y = 0;
            r.shelf_h = 0;
            r.atlas_full = false;
            r.cache_valid = false;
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

        fn addGlyph(r: *Renderer, font: *Font, cp: u21, style: FontStyle, cells: u32) Glyph {
            const b_opt: ?Bitmap = if (cells == 1 and boxdraw.isBox(cp))
                boxdraw.rasterize(r.gpa, &r.box_buf, cp, font.cell_w, font.cell_h, font.baseline) catch return .{}
            else
                font.rasterize(cp, style, cells) catch return .{};
            const b = b_opt orelse return .{};
            if (b.w > atlas_size or b.h > atlas_size) return .{};
            if (r.shelf_x + b.w > atlas_size) {
                r.shelf_x = 0;
                r.shelf_y += r.shelf_h + 1;
                r.shelf_h = 0;
            }
            if (r.shelf_y + b.h > atlas_size) {
                r.atlas_full = true;
                return .{};
            }
            r.rgba_buf.resize(r.gpa, b.w * b.h * 4) catch return .{};
            for (0..b.w * b.h) |i| {
                r.rgba_buf.items[i * 4 ..][0..3].* = b.data[i * 3 ..][0..3].*;
                r.rgba_buf.items[i * 4 + 3] = 255;
            }
            r.gpu.upload(r.shelf_x, r.shelf_y, b.w, b.h, r.rgba_buf.items);
            const g: Glyph = .{
                .x = @intCast(b.x),
                .y = @intCast(b.y),
                .w = @intCast(b.w),
                .h = @intCast(b.h),
                .u = @intCast(r.shelf_x),
                .v = @intCast(r.shelf_y),
            };
            r.shelf_x += b.w + 1;
            r.shelf_h = @max(r.shelf_h, b.h);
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
            const vi_changed = !std.meta.eql(f.vi_cursor, r.last_vi_cursor);

            const invalidate_all = !r.cache_valid or
                r.rows.items.len != g.lines or
                r.last_cols != g.cols or
                r.last_pad_x != f.pad_x or
                r.last_cell_w != font.cell_w or
                r.last_cell_h != font.cell_h or
                r.last_alt != t.alt_active or
                search_changed or
                !std.meta.eql(r.last_colors, t.colors);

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
                    (sel_changed and (c.had_selection or row_has_sel));

                if (need_rebuild) {
                    if (is_status_row) {
                        try r.buildStatusRow(c, t, font, f.status_bar.?, f.pad_x, py, cw, ch, g.cols);
                    } else {
                        try r.buildRow(c, t, font, f, row, row_id, y, py, cw, ch, is_cur_row, is_vi_row, row_has_sel, row_has_search, g.cols);
                    }
                    c.cells_ptr = row.cells.ptr;
                    c.row_id = row_id;
                    c.py = py;
                    c.had_cursor = is_cur_row;
                    c.had_vi_cursor = is_vi_row;
                    c.had_status = is_status_row;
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
            r.last_status_hash = status_hash;
            r.last_has_status = has_status;
            r.last_colors = t.colors;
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
            cols: usize,
        ) !void {
            out.back.clearRetainingCapacity();
            out.front.clearRetainingCapacity();
            const end = if (is_cur_row or is_vi_row or row_has_sel or row_has_search) cols else @min(row.used, row.cells.len);
            var run_x: usize = 0;
            var run_bg = t.colors.bg;
            for (0..end) |x| {
                const cell = row.cellAt(x);
                var fg = resolve(&t.colors, cell.fg, t.colors.fg);
                var bg = resolve(&t.colors, cell.bg, t.colors.bg);
                if (cell.flags.inverse) std.mem.swap(Rgb, &fg, &bg);
                if (row_has_search) if (f.search) |s| switch (s.matchAt(row_id, x)) {
                    .none => {},
                    .match => {
                        bg = palette.hex(0x665500);
                        fg = palette.hex(0xffffff);
                    },
                    .focused => {
                        bg = palette.hex(0xffa500);
                        fg = palette.hex(0x000000);
                    },
                };
                if (row_has_sel) if (f.selection) |s| if (s.contains(row_id, x)) std.mem.swap(Rgb, &fg, &bg);
                if (cell.flags.dim) fg = .{ .r = fg.r / 3 * 2, .g = fg.g / 3 * 2, .b = fg.b / 3 * 2 };
                const px: i32 = f.pad_x + @as(i32, @intCast(x)) * cw;

                const is_term_cursor = is_cur_row and y == t.cur.pos.y and x == t.cur.pos.x;
                const is_vi_cursor = is_vi_row and f.vi_cursor != null and f.vi_cursor.?.x == x;
                if (is_vi_cursor) {
                    const col = t.colors.cursor orelse palette.hex(0x00ffaa);
                    const w = if (cell.flags.wide) cw * 2 else cw;
                    try out.front.append(r.gpa, solid(px, py, w, ch, col));
                    fg = t.colors.bg;
                } else if (is_term_cursor) {
                    const col = t.colors.cursor orelse fg;
                    const w = if (cell.flags.wide) cw * 2 else cw;
                    if (!f.focused and f.unfocused_hollow) {
                        try r.outline(&out.front, px, py, w, ch, col);
                    } else if (f.cursor_on) switch (f.cursor.shape) {
                        .block => {
                            try out.front.append(r.gpa, solid(px, py, w, ch, col));
                            fg = bg;
                        },
                        .beam => try out.front.append(r.gpa, solid(px, py, @max(1, @divTrunc(cw * 3, 20)), ch, col)),
                        .underline => {
                            const h: i32 = @max(1, @divTrunc(cw * 3, 20));
                            try out.front.append(r.gpa, solid(px, py + ch - h, w, h, col));
                        },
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
                    try r.putGlyph(&out.front, font, @intCast(cell.cp), style, span, px, py, fg);
                    if (cell.extra != 0) for (t.extras.get(cell.extra).combining) |m| {
                        if (m == 0) break;
                        if (m != 0x200d and (m < 0xfe00 or m > 0xfe0f)) try r.putGlyph(&out.front, font, @intCast(m), style, span, px, py, fg);
                    };
                }
                try r.decorate(&out.front, t, font, cell, px, py, cw * @as(i32, @intCast(span)), fg);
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
                .kind = .glyph,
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
    p.feed(&t, "Z");
    try r.build(&t, &font, frame);
    try std.testing.expect(r.atlas_full);
    try std.testing.expect(!r.cache_valid);
    font.fill_atlas = false;
    r.clearAtlas();
    try expectSame(gpa, &r, &t, &font, frame);
}
