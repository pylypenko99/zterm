//! Platform-independent frame builder: turns the terminal into quads and packs the glyph atlas.
//! The GPU and font back ends are compile-time parameters, so calls into them are direct.
//!
//! Gpu needs: upload(x, y, w, h, rgba), present(clear, back, front), resize(w, h), width, height.
//! Font needs: rasterize(cp, style, cells), cell_w, cell_h, baseline, underline_y, strike_y, line_h.
const std = @import("std");
const core = @import("core");
const cellmod = core.cell;
const palette = core.palette;
const Terminal = core.terminal.Terminal;
const CursorStyle = core.terminal.CursorStyle;
const Selection = core.selection.Selection;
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
};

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
        back: std.ArrayList(Quad) = .empty,
        front: std.ArrayList(Quad) = .empty,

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
            const b = (font.rasterize(cp, style, cells) catch return .{}) orelse return .{};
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

        /// Builds the quads for a frame. The caller holds the terminal lock.
        pub fn build(r: *Renderer, t: *Terminal, font: *Font, f: Frame) !void {
            r.back.clearRetainingCapacity();
            r.front.clearRetainingCapacity();
            const g = t.screen();
            const cw: i32 = @intCast(font.cell_w);
            const ch: i32 = @intCast(font.cell_h);
            const first = g.history() - @min(f.offset, g.history());
            const show_cursor = t.modes.cursor_visible and f.offset == 0;

            for (0..g.lines) |y| {
                const cells = g.abs(first + y).cells;
                const py: i32 = f.pad_y + @as(i32, @intCast(y)) * ch;
                const row_id = g.evicted + first + y;
                var run_x: usize = 0;
                var run_bg = t.colors.bg;
                for (cells, 0..) |cell, x| {
                    var fg = resolve(&t.colors, cell.fg, t.colors.fg);
                    var bg = resolve(&t.colors, cell.bg, t.colors.bg);
                    if (cell.flags.inverse) std.mem.swap(Rgb, &fg, &bg);
                    if (f.selection) |s| if (s.contains(row_id, x)) std.mem.swap(Rgb, &fg, &bg);
                    if (cell.flags.dim) fg = .{ .r = fg.r / 3 * 2, .g = fg.g / 3 * 2, .b = fg.b / 3 * 2 };
                    const px: i32 = f.pad_x + @as(i32, @intCast(x)) * cw;

                    if (show_cursor and y == t.cur.pos.y and x == t.cur.pos.x) {
                        const col = t.colors.cursor orelse fg;
                        const w = if (cell.flags.wide) cw * 2 else cw;
                        if (!f.focused and f.unfocused_hollow) {
                            try r.outline(px, py, w, ch, col);
                        } else if (f.cursor_on) switch (f.cursor.shape) {
                            .block => {
                                try r.front.append(r.gpa, solid(px, py, w, ch, col));
                                fg = bg;
                            },
                            .beam => try r.front.append(r.gpa, solid(px, py, @max(1, @divTrunc(cw * 3, 20)), ch, col)),
                            .underline => {
                                const h: i32 = @max(1, @divTrunc(cw * 3, 20));
                                try r.front.append(r.gpa, solid(px, py + ch - h, w, h, col));
                            },
                        };
                    }

                    // Equal neighbouring backgrounds become one quad.
                    if (!std.meta.eql(bg, run_bg)) {
                        try r.background(t, f, run_x, x, py, cw, ch, run_bg);
                        run_x = x;
                        run_bg = bg;
                    }
                    if (cell.flags.tail or cell.flags.hidden) continue;
                    const span: u32 = if (cell.flags.wide) 2 else 1;
                    if (cell.cp > ' ') {
                        const style: FontStyle = @fromBackingInt(@intCast(@as(u2, @intFromBool(cell.flags.bold)) | @as(u2, @intFromBool(cell.flags.italic)) << 1));
                        try r.putGlyph(font, @intCast(cell.cp), style, span, px, py, fg);
                        if (cell.extra != 0) for (t.extras.get(cell.extra).combining) |m| {
                            if (m == 0) break;
                            if (m != 0x200d and (m < 0xfe00 or m > 0xfe0f)) try r.putGlyph(font, @intCast(m), style, span, px, py, fg);
                        };
                    }
                    try r.decorate(t, font, cell, px, py, cw * @as(i32, @intCast(span)), fg);
                }
                try r.background(t, f, run_x, cells.len, py, cw, ch, run_bg);
            }
        }

        fn solid(x: i32, y: i32, w: i32, h: i32, col: Rgb) Quad {
            return .{ .x = @intCast(x), .y = @intCast(y), .w = @intCast(w), .h = @intCast(h), .color = rgba(col) };
        }

        fn outline(r: *Renderer, x: i32, y: i32, w: i32, h: i32, col: Rgb) !void {
            try r.front.appendSlice(r.gpa, &.{
                solid(x, y, w, 1, col),
                solid(x, y + h - 1, w, 1, col),
                solid(x, y, 1, h, col),
                solid(x + w - 1, y, 1, h, col),
            });
        }

        fn background(r: *Renderer, t: *Terminal, f: Frame, from: usize, to: usize, py: i32, cw: i32, ch: i32, col: Rgb) !void {
            if (from == to or std.meta.eql(col, t.colors.bg)) return;
            const x: i32 = f.pad_x + @as(i32, @intCast(from)) * cw;
            try r.back.append(r.gpa, solid(x, py, @as(i32, @intCast(to - from)) * cw, ch, col));
        }

        fn putGlyph(r: *Renderer, font: *Font, cp: u21, style: FontStyle, span: u32, px: i32, py: i32, col: Rgb) !void {
            const g = r.glyph(font, cp, style, span);
            if (g.w == 0) return;
            try r.front.append(r.gpa, .{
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

        fn decorate(r: *Renderer, t: *Terminal, font: *Font, cell: cellmod.Cell, px: i32, py: i32, w: i32, fg: Rgb) !void {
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
                    try r.front.append(r.gpa, q);
                },
                .double => {
                    try r.front.append(r.gpa, solid(px, uy, w, lh, col));
                    try r.front.append(r.gpa, solid(px, uy - lh * 2, w, lh, col));
                },
                .curly => {
                    const h = @max(4, lh * 4);
                    var q = solid(px, py + @as(i32, @intCast(font.cell_h)) - h, w, h, col);
                    q.kind = .curly;
                    q.period = period;
                    try r.front.append(r.gpa, q);
                },
                .dotted, .dashed => {
                    var q = solid(px, uy, w, lh, col);
                    q.kind = .dashed;
                    q.period = if (fl.underline == .dotted) @intCast(lh * 2) else @max(2, period / 2);
                    try r.front.append(r.gpa, q);
                },
                else => try r.front.append(r.gpa, solid(px, uy, w, lh, col)),
            }
            if (fl.strike) try r.front.append(r.gpa, solid(px, py + font.strike_y, w, lh, fg));
            if (fl.overline) try r.front.append(r.gpa, solid(px, py, w, lh, fg));
        }
    };
}
