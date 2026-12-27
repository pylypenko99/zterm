//! Terminal state: applies parsed sequences to the grid. Knows nothing about windows or PTYs.
const std = @import("std");
const cell = @import("cell.zig");
const grid = @import("grid.zig");
const width = @import("width.zig");
const palette = @import("palette.zig");
const parser = @import("parser.zig");
const graphics = @import("graphics.zig");

const Cell = cell.Cell;
const Color = cell.Color;
const Csi = parser.Csi;

pub const version = "0.1.2";

pub const Charset = enum { ascii, graphics, uk };
pub const MouseMode = enum { off, click, drag, motion };
pub const CursorShape = enum { block, underline, beam };
pub const CursorStyle = struct { shape: CursorShape = .block, blink: bool = false };

pub const Modes = struct {
    app_cursor: bool = false,
    app_keypad: bool = false,
    origin: bool = false,
    autowrap: bool = true,
    insert: bool = false,
    newline: bool = false,
    cursor_visible: bool = true,
    bracketed_paste: bool = false,
    focus: bool = false,
    alt_scroll: bool = true,
    mouse: MouseMode = .off,
    mouse_sgr: bool = false,
    mouse_utf8: bool = false,
    /// Synchronized output: the renderer keeps the previous frame while set.
    sync: bool = false,
    /// Unicode grapheme clustering mode (CSI ?2027).
    grapheme_cluster: bool = false,
    /// Color scheme reporting (CSI ?2031).
    color_scheme_report: bool = false,
    /// In-band window resize notifications (CSI ?2048).
    in_band_resize: bool = false,
};

pub const ProgressState = enum(u8) { hidden = 0, normal = 1, @"error" = 2, indeterminate = 3, paused = 4 };
pub const Progress = struct {
    state: ProgressState = .hidden,
    value: u8 = 0,
};

pub const Notification = struct {
    title: std.ArrayList(u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    urgency: u8 = 1,
    chunk_open: bool = false,

    pub fn deinit(n: *Notification, gpa: std.mem.Allocator) void {
        n.title.deinit(gpa);
        n.body.deinit(gpa);
    }
};

pub const Osc52Policy = enum { disabled, only_copy, only_paste, copy_paste };

pub const Features = struct {
    osc8: bool = true,
    osc9: bool = true,
    osc99: bool = true,
    osc777: bool = true,
    progress_bar: bool = true,
    shell_integration: bool = true,
    kitty_graphics: bool = true,
    sixel: bool = true,
    color_scheme_reporting: bool = true,
    kitty_keyboard: bool = true,
    osc52: Osc52Policy = .only_copy,
};

const Cursor = struct {
    pos: grid.Pos = .{},
    /// Template for printed cells.
    pen: Cell = .{},
    extra: cell.Extra = .{},
    /// The last column was written; the next character wraps first.
    pending: bool = false,
    /// A zero-width joiner (U+200D) was just attached to the previous cell.
    zwj_pending: bool = false,
    /// An unpaired Regional Indicator was just printed under CSI ?2027.
    ri_pending: bool = false,
    charsets: [4]Charset = @splat(.ascii),
    gl: u2 = 0,
    origin: bool = false,
};

const Keyboard = struct {
    stack: [8]u8 = @splat(0),
    top: usize = 0,

    fn push(k: *Keyboard, v: u8) void {
        if (k.top == k.stack.len - 1) {
            std.mem.copyForwards(u8, k.stack[0 .. k.stack.len - 1], k.stack[1..]);
        } else k.top += 1;
        k.stack[k.top] = v;
    }
    fn pop(k: *Keyboard, n: usize) void {
        for (0..@min(n, k.stack.len)) |_| {
            k.stack[k.top] = 0;
            if (k.top > 0) k.top -= 1;
        }
    }
};

/// Things the front end must react to. It clears them after handling.
pub const Events = struct {
    bell: bool = false,
    title: bool = false,
    cwd: bool = false,
    colors: bool = false,
    clipboard_set: bool = false,
    clipboard_get: bool = false,
    notification: bool = false,
    progress: bool = false,
    cmd_started: bool = false,
    cmd_finished: bool = false,
};

pub const Terminal = struct {
    gpa: std.mem.Allocator,
    main: grid.Grid,
    alt: grid.Grid,
    alt_active: bool = false,
    cur: Cursor = .{},
    /// Saved cursors of the main and alternate screen.
    saved: [2]Cursor = @splat(.{}),
    top: usize = 0,
    bot: usize,
    modes: Modes = .{},
    tabs: []bool,
    extras: cell.Extras = .{},
    links: std.ArrayList(?[]u8) = .empty,
    link_ids: std.StringHashMapUnmanaged(u32) = .empty,
    free_link_ids: std.ArrayList(u32) = .empty,
    colors: palette.Palette = .{},
    base_colors: palette.Palette = .{},
    palette_gen: u64 = 0,
    /// null: use the configured style.
    cursor_style: ?CursorStyle = null,
    keyboard: [2]Keyboard = @splat(.{}),
    title: std.ArrayList(u8) = .empty,
    title_stack: std.ArrayList([]u8) = .empty,
    cwd: std.ArrayList(u8) = .empty,
    clipboard: std.ArrayList(u8) = .empty,
    /// Replies to be written to the PTY.
    reply: std.ArrayList(u8) = .empty,
    events: Events = .{},
    features: Features = .{},
    progress: Progress = .{},
    notification: Notification = .{},
    graphics: graphics.Store = .{},
    is_dark: bool = true,
    last_exit_code: ?i32 = null,
    cell_w: u32 = 8,
    cell_h: u32 = 16,
    win_w: u32 = 640,
    win_h: u32 = 384,
    last_cp: u21 = 0,

    const link_gc_threshold: usize = 2048;
    const link_hard_cap: usize = 16384;

    pub fn init(gpa: std.mem.Allocator, cols: usize, lines: usize, history: usize) !Terminal {
        var main = try grid.Grid.init(gpa, cols, lines, history);
        errdefer main.deinit();
        var alt = try grid.Grid.init(gpa, cols, lines, 0);
        errdefer alt.deinit();
        const tabs = try gpa.alloc(bool, main.cols);
        for (tabs, 0..) |*t, i| t.* = i % 8 == 0;
        return .{ .gpa = gpa, .main = main, .alt = alt, .bot = main.lines - 1, .tabs = tabs };
    }

    pub fn deinit(t: *Terminal) void {
        const gpa = t.gpa;
        t.main.deinit();
        t.alt.deinit();
        gpa.free(t.tabs);
        t.extras.deinit(gpa);
        for (t.links.items) |maybe_l| if (maybe_l) |l| gpa.free(l);
        t.links.deinit(gpa);
        t.free_link_ids.deinit(gpa);
        t.link_ids.deinit(gpa);
        for (t.title_stack.items) |s| gpa.free(s);
        t.title_stack.deinit(gpa);
        t.title.deinit(gpa);
        t.cwd.deinit(gpa);
        t.clipboard.deinit(gpa);
        t.reply.deinit(gpa);
        t.notification.deinit(gpa);
        t.graphics.deinit(gpa);
    }

    pub inline fn screen(t: *Terminal) *grid.Grid {
        return if (t.alt_active) &t.alt else &t.main;
    }

    pub fn keyboardFlags(t: *const Terminal) u8 {
        const k = &t.keyboard[@intFromBool(t.alt_active)];
        return k.stack[k.top];
    }

    pub fn linkUri(t: *const Terminal, id: u32) ?[]const u8 {
        if (id == 0 or id > t.links.items.len) return null;
        return t.links.items[id - 1];
    }

    pub fn resize(t: *Terminal, cols: usize, lines: usize) !void {
        const c = @max(cols, 2);
        const tabs = try t.gpa.alloc(bool, c);
        errdefer t.gpa.free(tabs);
        for (tabs, 0..) |*x, i| x.* = if (i < t.tabs.len) t.tabs[i] else i % 8 == 0;
        try t.main.resize(c, lines, if (t.alt_active) &t.saved[0].pos else &t.cur.pos, true);
        try t.alt.resize(c, lines, if (t.alt_active) &t.cur.pos else &t.saved[1].pos, false);
        t.gpa.free(t.tabs);
        t.tabs = tabs;
        t.cur.pending = false;
        t.top = 0;
        t.bot = t.main.lines - 1;
        for (&t.saved) |*s| {
            s.pos = .{ .x = @min(s.pos.x, c - 1), .y = @min(s.pos.y, t.bot) };
            s.pending = false;
        }
        if (t.modes.in_band_resize) t.reportResize();
    }

    pub fn reportResize(t: *Terminal) void {
        if (!t.modes.in_band_resize) return;
        const wp = if (t.win_w > 0) t.win_w else @as(u32, @intCast(t.main.cols)) * @max(1, t.cell_w);
        const hp = if (t.win_h > 0) t.win_h else @as(u32, @intCast(t.main.lines)) * @max(1, t.cell_h);
        t.send("\x1b[48;{d};{d};{d};{d}t", .{ t.main.lines, t.main.cols, hp, wp });
    }

    // Printing

    /// Blank cell carrying only the background, as erase operations require.
    fn blank(t: *const Terminal) Cell {
        return .{ .bg = t.cur.pen.bg };
    }

    /// Clears the other half of a wide character cut at column x.
    fn splitWide(row: *grid.Row, x: usize) void {
        if (x == 0 or x >= row.cells.len or !row.cells[x].flags.tail) return;
        for (row.cells[x - 1 ..][0..2]) |*c| {
            c.cp = 0;
            c.flags.wide = false;
            c.flags.tail = false;
        }
    }

    /// Clears an orphaned tail cell at `x` after `x - 1` was just overwritten by a run.
    fn clearOrphanTail(row: *grid.Row, x: usize) void {
        if (x >= row.cells.len or !row.cells[x].flags.tail) return;
        row.cells[x].cp = 0;
        row.cells[x].flags.wide = false;
        row.cells[x].flags.tail = false;
    }

    fn wrap(t: *Terminal) void {
        t.screen().row(t.cur.pos.y).wrapped = true;
        t.cur.pos.x = 0;
        t.cur.pending = false;
        t.lineFeed();
    }

    pub fn printAscii(t: *Terminal, text: []const u8) void {
        t.cur.zwj_pending = false;
        t.cur.ri_pending = false;
        if (t.modes.insert or t.cur.charsets[t.cur.gl] != .ascii) {
            for (text) |b| t.print(b);
            return;
        }
        const cols = t.main.cols;
        const x0 = t.cur.pos.x;
        // Fast single-byte path for very short lines (e.g. "y\r\n").
        if (text.len == 1 and !t.cur.pending and x0 + 1 < cols) {
            const row = t.screen().row(t.cur.pos.y);
            if (row.has_wide) {
                splitWide(row, x0);
                splitWide(row, x0 + 1);
            }
            var c = t.cur.pen;
            c.cp = text[0];
            row.cells[x0] = c;
            row.touch(x0 + 1);
            row.dirty = true;
            t.cur.pos.x = x0 + 1;
            t.last_cp = text[0];
            return;
        }
        // Fast single-row path for the common case (no wrap, no insert, ASCII charset).
        if (!t.cur.pending and x0 + text.len < cols) {
            const row = t.screen().row(t.cur.pos.y);
            if (row.has_wide) {
                splitWide(row, x0);
                splitWide(row, x0 + text.len);
            }
            var c = t.cur.pen;
            const dst = row.cells[x0..][0..text.len];
            for (dst, text) |*d, b| {
                c.cp = b;
                d.* = c;
            }
            row.touch(x0 + text.len);
            row.dirty = true;
            t.cur.pos.x = x0 + text.len;
            t.last_cp = text[text.len - 1];
            return;
        }
        var s = text;
        while (s.len > 0) {
            if (t.cur.pending and t.modes.autowrap) t.wrap();
            const row = t.screen().row(t.cur.pos.y);
            const x = t.cur.pos.x;
            const n = @min(cols - x, s.len);
            if (row.has_wide) {
                splitWide(row, x);
                splitWide(row, x + n);
            }
            var c = t.cur.pen;
            for (row.cells[x..][0..n], s[0..n]) |*dst, b| {
                c.cp = b;
                dst.* = c;
            }
            row.touch(x + n);
            row.dirty = true;
            s = s[n..];
            if (x + n == cols) {
                t.cur.pos.x = cols - 1;
                t.cur.pending = true;
            } else t.cur.pos.x = x + n;
        }
        t.last_cp = text[text.len - 1];
    }

    inline fn isEmojiModifier(cp: u21) bool {
        return cp >= 0x1f3fb and cp <= 0x1f3ff;
    }

    pub fn printRun(t: *Terminal, cps: []const u21) void {
        if (cps.len == 0) return;
        if (t.cur.zwj_pending or t.cur.ri_pending or t.modes.insert or !t.modes.autowrap or t.cur.charsets[t.cur.gl] != .ascii) {
            for (cps) |cp| t.print(cp);
            return;
        }
        if (t.modes.grapheme_cluster) {
            for (cps) |cp| {
                if (cp == 0xFE0F or width.isRegionalIndicator(cp) or width.isHangulV(cp) or width.isHangulT(cp)) {
                    for (cps) |c2| t.print(c2);
                    return;
                }
            }
        }
        const cols = t.main.cols;
        var row = t.screen().row(t.cur.pos.y);
        // `x == cols` represents pos.x = cols - 1 with pending wrap set.
        var x: usize = if (t.cur.pending) cols else t.cur.pos.x;
        var row_started = false;
        var zwj = false;
        var narrow = t.cur.pen;
        var wide_head = t.cur.pen;
        wide_head.flags.wide = true;
        var wide_tail = t.cur.pen;
        wide_tail.cp = 0;
        wide_tail.flags.tail = true;
        var last_cp: u21 = 0;

        for (cps) |cp| {
            // Fast emoji skin-tone check only for astral codepoints.
            if (cp >= 0x10000 and isEmojiModifier(cp)) {
                if (row_started) {
                    if (x == cols) row.touch(cols) else {
                        if (row.has_wide) clearOrphanTail(row, x);
                        row.touch(x);
                    }
                    row.dirty = true;
                    row_started = false;
                }
                if (x == cols) {
                    t.cur.pos.x = cols - 1;
                    t.cur.pending = true;
                } else {
                    t.cur.pos.x = x;
                    t.cur.pending = false;
                }
                t.print(cp);
                row = t.screen().row(t.cur.pos.y);
                x = if (t.cur.pending) cols else t.cur.pos.x;
                last_cp = t.last_cp;
                continue;
            }
            const w = width.of(cp);
            if (w == 1 or w == 2) {
                if (zwj) {
                    zwj = false;
                    t.cur.zwj_pending = false;
                    if (row_started) {
                        if (x == cols) row.touch(cols) else {
                            if (row.has_wide) clearOrphanTail(row, x);
                            row.touch(x);
                        }
                        row.dirty = true;
                        row_started = false;
                    }
                    if (x == cols) {
                        t.cur.pos.x = cols - 1;
                        t.cur.pending = true;
                    } else {
                        t.cur.pos.x = x;
                        t.cur.pending = false;
                    }
                    t.combine(cp);
                    continue;
                }
                if (w == 1) {
                    if (x == cols) {
                        if (row_started) {
                            row.touch(cols);
                            row.dirty = true;
                        }
                        t.wrap();
                        row = t.screen().row(t.cur.pos.y);
                        x = 0;
                        row_started = false;
                    }
                    if (!row_started) {
                        if (row.has_wide) splitWide(row, x);
                        row_started = true;
                    }
                    narrow.cp = cp;
                    row.cells[x] = narrow;
                    x += 1;
                    last_cp = cp;
                } else {
                    if (x + 2 > cols) {
                        if (x < cols) {
                            if (row.has_wide) {
                                if (row_started) clearOrphanTail(row, x) else splitWide(row, x);
                            }
                            row.cells[x].flags.filler = true;
                            row.used = cols;
                            row.dirty = true;
                        } else if (row_started) {
                            row.touch(cols);
                            row.dirty = true;
                        }
                        t.wrap();
                        row = t.screen().row(t.cur.pos.y);
                        x = 0;
                        row_started = false;
                    }
                    if (!row_started) {
                        if (row.has_wide) splitWide(row, x);
                        row_started = true;
                    }
                    row.has_wide = true;
                    wide_head.cp = cp;
                    row.cells[x] = wide_head;
                    row.cells[x + 1] = wide_tail;
                    x += 2;
                    last_cp = cp;
                }
            } else {
                if (row_started) {
                    if (x == cols) {
                        row.touch(cols);
                    } else {
                        if (row.has_wide) clearOrphanTail(row, x);
                        row.touch(x);
                    }
                    row.dirty = true;
                    row_started = false;
                }
                if (x == cols) {
                    t.cur.pos.x = cols - 1;
                    t.cur.pending = true;
                } else {
                    t.cur.pos.x = x;
                    t.cur.pending = false;
                }
                t.combine(cp);
                if (cp == 0x200d) zwj = true;
            }
        }
        if (row_started) {
            if (x == cols) {
                t.cur.pos.x = cols - 1;
                t.cur.pending = true;
                row.touch(cols);
            } else {
                t.cur.pos.x = x;
                t.cur.pending = false;
                if (row.has_wide) clearOrphanTail(row, x);
                row.touch(x);
            }
            row.dirty = true;
        }
        if (last_cp != 0) t.last_cp = last_cp;
    }

    fn widenPrevCell(t: *Terminal, row: *grid.Row, x: usize) void {
        if (row.cells[x].flags.wide) return;
        if (x + 1 >= t.main.cols or t.cur.pending or t.cur.pos.x != x + 1) return;
        if (row.has_wide) {
            splitWide(row, x + 1);
            splitWide(row, x + 2);
        }
        row.cells[x].flags.wide = true;
        row.has_wide = true;
        row.cells[x + 1] = .{
            .cp = 0,
            .fg = row.cells[x].fg,
            .bg = row.cells[x].bg,
            .flags = .{ .tail = true },
        };
        if (x + 2 >= t.main.cols) {
            t.cur.pos.x = t.main.cols - 1;
            t.cur.pending = true;
        } else {
            t.cur.pos.x = x + 2;
        }
        row.touch(x + 2);
        row.dirty = true;
    }

    fn prevCellIndex(t: *Terminal, row: *grid.Row) ?usize {
        var x = t.cur.pos.x;
        if (!t.cur.pending) {
            if (x == 0) return null;
            x -= 1;
        }
        if (row.cells[x].flags.tail and x > 0) x -= 1;
        if (row.cells[x].cp == 0) return null;
        return x;
    }

    fn lastCpInCell(t: *const Terminal, c: cell.Cell) u21 {
        if (c.extra == 0) return @intCast(c.cp);
        const e = t.extras.get(c.extra);
        var last: u21 = @intCast(c.cp);
        for (e.combining) |slot| {
            if (slot != 0) last = @intCast(slot);
        }
        return last;
    }

    pub fn print(t: *Terminal, raw: u21) void {
        const cp = translate(t.cur.charsets[t.cur.gl], raw);
        const w: usize = width.of(cp);
        if (t.cur.zwj_pending) {
            t.cur.zwj_pending = false;
            t.cur.ri_pending = false;
            if (w > 0) return t.combine(cp);
        }
        if (w == 0) return t.combine(cp);
        var set_ri = false;
        if (t.modes.grapheme_cluster) {
            if (width.isRegionalIndicator(cp)) {
                if (t.cur.ri_pending) {
                    t.cur.ri_pending = false;
                    const row = t.screen().row(t.cur.pos.y);
                    const prev_x = t.prevCellIndex(row);
                    t.combine(cp);
                    if (prev_x) |px| t.widenPrevCell(row, px);
                    return;
                }
                set_ri = true;
            } else {
                t.cur.ri_pending = false;
                if (width.isHangulV(cp)) {
                    const row = t.screen().row(t.cur.pos.y);
                    if (t.prevCellIndex(row)) |px| {
                        const prev = t.lastCpInCell(row.cells[px]);
                        if (width.isHangulL(prev) or width.isHangulLV(prev) or width.isHangulV(prev)) {
                            return t.combine(cp);
                        }
                    }
                } else if (width.isHangulT(cp)) {
                    const row = t.screen().row(t.cur.pos.y);
                    if (t.prevCellIndex(row)) |px| {
                        const prev = t.lastCpInCell(row.cells[px]);
                        if (width.isHangulV(prev) or width.isHangulLV(prev) or width.isHangulLVT(prev) or width.isHangulT(prev)) {
                            return t.combine(cp);
                        }
                    }
                }
            }
        } else {
            t.cur.ri_pending = false;
        }
        if (cp >= 0x10000 and isEmojiModifier(cp)) {
            const row = t.screen().row(t.cur.pos.y);
            var px = t.cur.pos.x;
            if (!t.cur.pending) {
                if (px > 0) px -= 1 else px = 0;
            }
            if (row.cells[px].flags.tail and px > 0) px -= 1;
            if (row.cells[px].cp >= 0x2600) return t.combine(cp);
        }
        const cols = t.main.cols;
        if (t.cur.pending and t.modes.autowrap) t.wrap();
        if (t.cur.pos.x + w > cols) {
            if (!t.modes.autowrap) return;
            const last = t.screen().row(t.cur.pos.y);
            if (last.has_wide) splitWide(last, t.cur.pos.x);
            last.cells[t.cur.pos.x].flags.filler = true;
            last.used = cols;
            last.dirty = true;
            t.wrap();
        }
        if (t.modes.insert) t.insertBlanks(w);
        const row = t.screen().row(t.cur.pos.y);
        const x = t.cur.pos.x;
        if (row.has_wide) {
            splitWide(row, x);
            splitWide(row, x + w);
        }
        var c = t.cur.pen;
        c.cp = cp;
        c.flags.wide = w == 2;
        row.cells[x] = c;
        if (w == 2) {
            row.has_wide = true;
            c.cp = 0;
            c.flags.wide = false;
            c.flags.tail = true;
            row.cells[x + 1] = c;
        }
        row.touch(x + w);
        row.dirty = true;
        if (x + w >= cols) {
            t.cur.pos.x = cols - 1;
            t.cur.pending = true;
        } else t.cur.pos.x = x + w;
        t.last_cp = cp;
        t.cur.ri_pending = set_ri;
    }

    /// Attaches a zero-width character (or ZWJ-joined emoji) to the previously printed cell.
    fn combine(t: *Terminal, cp: u21) void {
        const row = t.screen().row(t.cur.pos.y);
        const x = t.prevCellIndex(row) orelse return;
        const c = &row.cells[x];
        var e = t.extras.get(c.extra);
        for (&e.combining) |*slot| if (slot.* == 0) {
            slot.* = cp;
            const id = t.extras.intern(t.gpa, e);
            if (id != 0) c.extra = id;
            if (cp == 0x200d) t.cur.zwj_pending = true;
            row.dirty = true;
            if (t.modes.grapheme_cluster and cp == 0xFE0F and !c.flags.wide and width.isEmojiPresentationUpgradeable(@intCast(c.cp))) {
                t.widenPrevCell(row, x);
            }
            return;
        };
    }

    fn translate(set: Charset, cp: u21) u21 {
        const table = [_]u21{
            0x25c6, 0x2592, 0x2409, 0x240c, 0x240d, 0x240a, 0x00b0, 0x00b1,
            0x2424, 0x240b, 0x2518, 0x2510, 0x250c, 0x2514, 0x253c, 0x23ba,
            0x23bb, 0x2500, 0x23bc, 0x23bd, 0x251c, 0x2524, 0x2534, 0x252c,
            0x2502, 0x2264, 0x2265, 0x03c0, 0x2260, 0x00a3, 0x00b7,
        };
        return switch (set) {
            .ascii => cp,
            .uk => if (cp == '#') 0xa3 else cp,
            .graphics => if (cp >= 0x60 and cp <= 0x7e) table[cp - 0x60] else cp,
        };
    }

    // Movement and editing

    fn lineFeed(t: *Terminal) void {
        if (t.cur.pos.y == t.bot) {
            t.screen().scrollUp(t.top, t.bot, 1, t.blank());
        } else if (t.cur.pos.y + 1 < t.main.lines) t.cur.pos.y += 1;
    }

    fn reverseIndex(t: *Terminal) void {
        t.cur.pending = false;
        if (t.cur.pos.y == t.top) {
            t.screen().scrollDown(t.top, t.bot, 1, t.blank());
        } else t.cur.pos.y -|= 1;
    }

    fn setCol(t: *Terminal, x: usize) void {
        t.cur.pos.x = @min(x, t.main.cols - 1);
        t.cur.pending = false;
        t.cur.zwj_pending = false;
        t.cur.ri_pending = false;
    }

    /// Absolute row, honouring origin mode.
    fn setRow(t: *Terminal, y: usize) void {
        t.cur.pos.y = if (t.modes.origin) @min(t.top + y, t.bot) else @min(y, t.main.lines - 1);
        t.cur.pending = false;
        t.cur.zwj_pending = false;
        t.cur.ri_pending = false;
    }

    fn moveUp(t: *Terminal, n: usize) void {
        const limit = if (t.cur.pos.y >= t.top) t.top else 0;
        t.cur.pos.y = @max(t.cur.pos.y -| n, limit);
        t.cur.pending = false;
        t.cur.zwj_pending = false;
        t.cur.ri_pending = false;
    }

    fn moveDown(t: *Terminal, n: usize) void {
        const limit = if (t.cur.pos.y <= t.bot) t.bot else t.main.lines - 1;
        t.cur.pos.y = @min(t.cur.pos.y + n, limit);
        t.cur.pending = false;
        t.cur.zwj_pending = false;
        t.cur.ri_pending = false;
    }

    fn tab(t: *Terminal, n: usize) void {
        for (0..@min(n, t.tabs.len)) |_| {
            var x = t.cur.pos.x + 1;
            while (x < t.tabs.len and !t.tabs[x]) x += 1;
            t.setCol(x);
        }
    }

    fn backTab(t: *Terminal, n: usize) void {
        for (0..@min(n, t.tabs.len)) |_| {
            var x = t.cur.pos.x -| 1;
            while (x > 0 and !t.tabs[x]) x -= 1;
            t.setCol(x);
        }
    }

    fn eraseCells(t: *Terminal, y: usize, from: usize, to: usize) void {
        const row = t.screen().row(y);
        const end = @min(to, row.cells.len);
        if (from >= end) return;
        if (row.has_wide) {
            splitWide(row, from);
            splitWide(row, end);
        }
        const b = t.blank();
        if (b.isDefault()) {
            if (from < row.used) @memset(row.cells[from..@min(end, row.used)], b);
            if (end >= row.used) row.used = @min(row.used, from);
        } else {
            @memset(row.cells[from..end], b);
            row.touch(end);
        }
        if (end == row.cells.len) row.wrapped = false;
        row.dirty = true;
    }

    fn insertBlanks(t: *Terminal, count: usize) void {
        const row = t.screen().row(t.cur.pos.y);
        const x = t.cur.pos.x;
        const n = @min(count, row.cells.len - x);
        if (row.has_wide) {
            splitWide(row, x);
            splitWide(row, row.cells.len - n);
        }
        const keep = row.cells.len - x - n;
        std.mem.copyBackwards(Cell, row.cells[x + n ..], row.cells[x..][0..keep]);
        @memset(row.cells[x..][0..n], t.blank());
        row.used = row.cells.len;
        row.wrapped = false;
        row.dirty = true;
        t.cur.pending = false;
    }

    fn deleteCells(t: *Terminal, count: usize) void {
        const row = t.screen().row(t.cur.pos.y);
        const x = t.cur.pos.x;
        const n = @min(count, row.cells.len - x);
        if (row.has_wide) {
            splitWide(row, x);
            splitWide(row, x + n);
        }
        const keep = row.cells.len - x - n;
        std.mem.copyForwards(Cell, row.cells[x..][0..keep], row.cells[x + n ..]);
        @memset(row.cells[x + keep ..], t.blank());
        row.used = row.cells.len;
        row.wrapped = false;
        row.dirty = true;
        t.cur.pending = false;
    }

    fn eraseDisplay(t: *Terminal, mode: u16) void {
        const g = t.screen();
        const p = t.cur.pos;
        switch (mode) {
            0 => {
                t.eraseCells(p.y, p.x, g.cols);
                for (p.y + 1..g.lines) |y| g.clearRow(y, t.blank());
            },
            1 => {
                for (0..p.y) |y| g.clearRow(y, t.blank());
                t.eraseCells(p.y, 0, p.x + 1);
            },
            2 => {
                // Like Alacritty, keep the cleared screen reachable in history.
                if (!t.alt_active) {
                    var n = g.lines;
                    while (n > 0 and grid.Grid.contentLen(g.row(n - 1)) == 0) n -= 1;
                    if (n > 0) g.scrollUp(0, g.lines - 1, n, t.blank());
                }
                for (0..g.lines) |y| g.clearRow(y, t.blank());
            },
            3 => g.clearHistory(),
            else => {},
        }
        t.cur.pending = false;
    }

    // State

    fn saveCursor(t: *Terminal) void {
        t.cur.origin = t.modes.origin;
        t.saved[@intFromBool(t.alt_active)] = t.cur;
    }

    fn restoreCursor(t: *Terminal) void {
        t.cur = t.saved[@intFromBool(t.alt_active)];
        t.modes.origin = t.cur.origin;
    }

    fn setAlt(t: *Terminal, on: bool, clear: bool) void {
        if (t.alt_active == on) return;
        t.alt_active = on;
        const g = t.screen();
        if (on and clear) for (0..g.lines) |y| g.clearRow(y, .{});
        for (0..g.lines) |y| g.row(y).dirty = true;
        t.cur.pending = false;
    }

    pub fn reset(t: *Terminal) void {
        for (0..t.alt.lines) |y| t.alt.clearRow(y, .{});
        for (0..t.main.lines) |y| t.main.clearRow(y, .{});
        t.main.clearHistory();
        t.alt_active = false;
        t.cur = .{};
        t.saved = @splat(.{});
        t.top = 0;
        t.bot = t.main.lines - 1;
        t.modes = .{};
        for (t.tabs, 0..) |*x, i| x.* = i % 8 == 0;
        t.colors = t.base_colors;
        t.cursor_style = null;
        t.keyboard = @splat(.{});
        t.events.colors = true;
    }

    fn updateExtra(t: *Terminal) void {
        t.cur.pen.extra = t.extras.intern(t.gpa, t.cur.extra);
    }

    fn send(t: *Terminal, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
        t.reply.appendSlice(t.gpa, s) catch {};
    }

    fn setText(t: *Terminal, dst: *std.ArrayList(u8), s: []const u8) void {
        dst.clearRetainingCapacity();
        dst.appendSlice(t.gpa, s) catch {};
    }

    // Parser callbacks

    pub inline fn crlf(t: *Terminal) void {
        t.cur.pos.x = 0;
        t.cur.pending = false;
        t.cur.zwj_pending = false;
        if (t.cur.pos.y == t.bot) {
            t.screen().scrollUp(t.top, t.bot, 1, t.blank());
        } else if (t.cur.pos.y + 1 < t.main.lines) t.cur.pos.y += 1;
    }

    pub fn execute(t: *Terminal, b: u8) void {
        switch (b) {
            0x07 => t.events.bell = true,
            0x08 => t.setCol(t.cur.pos.x -| 1),
            0x09 => t.tab(1),
            0x0a...0x0c => {
                t.cur.pending = false;
                t.cur.zwj_pending = false;
                if (t.modes.newline) t.cur.pos.x = 0;
                t.lineFeed();
            },
            0x0d => t.setCol(0),
            0x0e => t.cur.gl = 1,
            0x0f => t.cur.gl = 0,
            else => {},
        }
    }

    pub fn esc(t: *Terminal, inter: u8, final: u8) void {
        switch (inter) {
            0 => switch (final) {
                '7' => t.saveCursor(),
                '8' => t.restoreCursor(),
                'D' => {
                    t.cur.pending = false;
                    t.lineFeed();
                },
                'E' => {
                    t.setCol(0);
                    t.lineFeed();
                },
                'H' => t.tabs[t.cur.pos.x] = true,
                'M' => t.reverseIndex(),
                'Z' => t.deviceAttributes(),
                'c' => t.reset(),
                '=' => t.modes.app_keypad = true,
                '>' => t.modes.app_keypad = false,
                'n' => t.cur.gl = 2,
                'o' => t.cur.gl = 3,
                else => {},
            },
            '(', ')', '*', '+' => t.cur.charsets[inter - '('] = switch (final) {
                '0' => .graphics,
                'A' => .uk,
                else => .ascii,
            },
            '#' => if (final == '8') {
                const g = t.screen();
                for (0..g.lines) |y| g.clearRow(y, .{ .cp = 'E' });
                t.top = 0;
                t.bot = t.main.lines - 1;
                t.modes.origin = false;
                t.cur.pos = .{};
                t.cur.pending = false;
                t.cur.zwj_pending = false;
                t.cur.ri_pending = false;
            },
            else => {},
        }
    }

    fn deviceAttributes(t: *Terminal) void {
        // Advertise VT220 (62), optional Sixel (4), and ANSI color (22).
        if (t.features.sixel) {
            t.send("\x1b[?62;4;22c", .{});
        } else {
            t.send("\x1b[?62;22c", .{});
        }
    }

    pub fn setColorScheme(t: *Terminal, dark: bool) void {
        t.is_dark = dark;
        if (t.features.color_scheme_reporting and t.modes.color_scheme_report) {
            t.send("\x1b[?997;{d}n", .{@as(u8, if (dark) 1 else 2)});
        }
    }

    pub fn csi(t: *Terminal, c: Csi) void {
        t.cur.zwj_pending = false;
        const n: usize = c.get(0, 1);
        if (c.inter != 0) return t.csiInter(c);
        switch (c.prefix) {
            0 => {},
            '?' => switch (c.final) {
                'h', 'l' => {
                    for (c.params) |p| t.setMode(p, c.final == 'h');
                    return;
                },
                'J' => return t.eraseDisplay(c.get(0, 0)),
                'K' => {},
                'u' => {
                    if (t.features.kitty_keyboard) t.send("\x1b[?{d}u", .{t.keyboardFlags()});
                    return;
                },
                'n' => {
                    switch (c.get(0, 0)) {
                        6 => {
                            const y = if (t.modes.origin) t.cur.pos.y -| t.top else t.cur.pos.y;
                            t.send("\x1b[?{d};{d}R", .{ y + 1, t.cur.pos.x + 1 });
                        },
                        996 => if (t.features.color_scheme_reporting) t.send("\x1b[?997;{d}n", .{@as(u8, if (t.is_dark) 1 else 2)}),
                        else => {},
                    }
                    return;
                },
                else => return,
            },
            else => return t.csiPrivate(c),
        }
        switch (c.final) {
            '@' => t.insertBlanks(n),
            'A' => t.moveUp(n),
            'B', 'e' => t.moveDown(n),
            'C', 'a' => t.setCol(t.cur.pos.x + n),
            'D' => t.setCol(t.cur.pos.x -| n),
            'E' => {
                t.moveDown(n);
                t.setCol(0);
            },
            'F' => {
                t.moveUp(n);
                t.setCol(0);
            },
            'G', '`' => t.setCol(n - 1),
            'H', 'f' => {
                t.setRow(n - 1);
                t.setCol(c.get(1, 1) - 1);
            },
            'I' => t.tab(n),
            'J' => t.eraseDisplay(c.get(0, 0)),
            'K' => {
                const p = t.cur.pos;
                switch (c.get(0, 0)) {
                    0 => t.eraseCells(p.y, p.x, t.main.cols),
                    1 => t.eraseCells(p.y, 0, p.x + 1),
                    2 => t.eraseCells(p.y, 0, t.main.cols),
                    else => {},
                }
                t.cur.pending = false;
            },
            'L', 'M' => if (t.cur.pos.y >= t.top and t.cur.pos.y <= t.bot) {
                const g = t.screen();
                if (c.final == 'L') {
                    g.scrollDown(t.cur.pos.y, t.bot, n, t.blank());
                } else g.deleteLines(t.cur.pos.y, t.bot, n, t.blank());
                t.setCol(0);
            },
            'P' => t.deleteCells(n),
            'S' => t.screen().scrollUp(t.top, t.bot, n, t.blank()),
            'T' => t.screen().scrollDown(t.top, t.bot, n, t.blank()),
            'X' => {
                t.eraseCells(t.cur.pos.y, t.cur.pos.x, t.cur.pos.x + n);
                t.cur.pending = false;
            },
            'Z' => t.backTab(n),
            'b' => if (t.last_cp != 0) {
                // Bounded so that a hostile count cannot stall the terminal.
                for (0..@min(n, t.main.cols * t.main.lines)) |_| t.print(t.last_cp);
            },
            'c' => t.deviceAttributes(),
            'd' => t.setRow(n - 1),
            'g' => switch (c.get(0, 0)) {
                0 => t.tabs[t.cur.pos.x] = false,
                3 => @memset(t.tabs, false),
                else => {},
            },
            'h', 'l' => for (c.params) |p| switch (p) {
                4 => t.modes.insert = c.final == 'h',
                20 => t.modes.newline = c.final == 'h',
                else => {},
            },
            'm' => t.sgr(c),
            'n' => switch (c.get(0, 0)) {
                5 => t.send("\x1b[0n", .{}),
                6 => {
                    const y = if (t.modes.origin) t.cur.pos.y -| t.top else t.cur.pos.y;
                    t.send("\x1b[{d};{d}R", .{ y + 1, t.cur.pos.x + 1 });
                },
                else => {},
            },
            'r' => {
                const bot = @min(c.get(1, std.math.maxInt(u16)), t.main.lines);
                if (n < bot) {
                    t.top = n - 1;
                    t.bot = bot - 1;
                    t.setRow(0);
                    t.setCol(0);
                }
            },
            's' => t.saveCursor(),
            'u' => t.restoreCursor(),
            't' => switch (c.get(0, 0)) {
                14 => t.send("\x1b[4;{d};{d}t", .{ t.win_h, t.win_w }),
                16 => t.send("\x1b[6;{d};{d}t", .{ t.cell_h, t.cell_w }),
                18 => t.send("\x1b[8;{d};{d}t", .{ t.main.lines, t.main.cols }),
                22 => if (t.title_stack.items.len < 64) {
                    const s = t.gpa.dupe(u8, t.title.items) catch return;
                    t.title_stack.append(t.gpa, s) catch t.gpa.free(s);
                },
                23 => if (t.title_stack.pop()) |s| {
                    defer t.gpa.free(s);
                    t.setText(&t.title, s);
                    t.events.title = true;
                },
                else => {},
            },
            else => {},
        }
    }

    fn csiInter(t: *Terminal, c: Csi) void {
        if (c.inter == ' ' and c.final == 'q') {
            const s = c.get(0, 0);
            t.cursor_style = switch (s) {
                1...6 => .{ .shape = @enumFromInt((s - 1) / 2), .blink = s % 2 == 1 },
                else => null,
            };
        } else if (c.inter == '!' and c.final == 'p') {
            t.modes = .{};
            t.cur.pen = .{};
            t.cur.extra = .{};
            t.cur.pending = false;
            t.cur.zwj_pending = false;
            t.cur.ri_pending = false;
            t.cur.origin = false;
            t.cur.charsets = @splat(.ascii);
            t.cur.gl = 0;
            t.saved[@intFromBool(t.alt_active)] = .{};
            t.top = 0;
            t.bot = t.main.lines - 1;
        } else if (c.inter == '$' and c.final == 'p') {
            const p = c.get(0, 0);
            const on: ?bool = if (c.prefix == '?') t.getMode(p) else switch (p) {
                4 => t.modes.insert,
                20 => t.modes.newline,
                else => null,
            };
            const state: u8 = if (on) |v| (if (v) 1 else 2) else 0;
            if (c.prefix == '?') {
                t.send("\x1b[?{d};{d}$y", .{ p, state });
            } else t.send("\x1b[{d};{d}$y", .{ p, state });
        }
    }

    fn csiPrivate(t: *Terminal, c: Csi) void {
        const k = &t.keyboard[@intFromBool(t.alt_active)];
        const flags: u8 = @truncate(c.get(0, 0) & 0x1f);
        switch (c.final) {
            'c' => if (c.prefix == '>') t.send("\x1b[>0;100;1c", .{}),
            'q' => if (c.prefix == '>') t.send("\x1bP>|zterm " ++ version ++ "\x1b\\", .{}),
            'u' => if (t.features.kitty_keyboard) switch (c.prefix) {
                '>' => k.push(flags),
                '<' => k.pop(c.get(0, 1)),
                '=' => switch (c.get(1, 1)) {
                    1 => k.stack[k.top] = flags,
                    2 => k.stack[k.top] |= flags,
                    3 => k.stack[k.top] &= ~flags,
                    else => {},
                },
                else => {},
            },
            else => {},
        }
    }

    fn setMode(t: *Terminal, p: u16, on: bool) void {
        const m = &t.modes;
        switch (p) {
            1 => m.app_cursor = on,
            6 => {
                m.origin = on;
                t.setRow(0);
                t.setCol(0);
            },
            7 => m.autowrap = on,
            12 => {
                var s = t.cursor_style orelse CursorStyle{};
                s.blink = on;
                t.cursor_style = s;
            },
            25 => m.cursor_visible = on,
            47 => t.setAlt(on, false),
            1000 => m.mouse = if (on) .click else .off,
            1002 => m.mouse = if (on) .drag else .off,
            1003 => m.mouse = if (on) .motion else .off,
            1004 => m.focus = on,
            1005 => m.mouse_utf8 = on,
            1006 => m.mouse_sgr = on,
            1007 => m.alt_scroll = on,
            1047 => t.setAlt(on, true),
            1048 => if (on) t.saveCursor() else t.restoreCursor(),
            1049 => if (on != t.alt_active) {
                if (on) t.saveCursor();
                t.setAlt(on, true);
                if (!on) t.restoreCursor();
            },
            2004 => m.bracketed_paste = on,
            2026 => m.sync = on,
            2027 => m.grapheme_cluster = on,
            2031 => m.color_scheme_report = on,
            2048 => {
                m.in_band_resize = on;
                if (on) t.reportResize();
            },
            else => {},
        }
    }

    fn getMode(t: *const Terminal, p: u16) ?bool {
        const m = &t.modes;
        return switch (p) {
            1 => m.app_cursor,
            6 => m.origin,
            7 => m.autowrap,
            12 => (t.cursor_style orelse CursorStyle{}).blink,
            25 => m.cursor_visible,
            47, 1047, 1049 => t.alt_active,
            1000 => m.mouse == .click,
            1002 => m.mouse == .drag,
            1003 => m.mouse == .motion,
            1004 => m.focus,
            1005 => m.mouse_utf8,
            1006 => m.mouse_sgr,
            1007 => m.alt_scroll,
            2004 => m.bracketed_paste,
            2026 => m.sync,
            2027 => m.grapheme_cluster,
            2031 => m.color_scheme_report,
            2048 => m.in_band_resize,
            else => null,
        };
    }

    fn sgr(t: *Terminal, c: Csi) void {
        const pen = &t.cur.pen;
        const f = &pen.flags;
        if (c.params.len == 0 or (c.params.len == 1 and c.params[0] == 0)) return t.resetPen();
        const has_sub = c.sub != 0;
        var i: usize = 0;
        while (i < c.params.len) : (i += 1) {
            const p = c.params[i];
            switch (p) {
                0 => t.resetPen(),
                1 => f.bold = true,
                2 => f.dim = true,
                3 => f.italic = true,
                4 => {
                    f.underline = .single;
                    if (has_sub and c.isSub(i + 1)) {
                        i += 1;
                        f.underline = if (c.params[i] <= 5) @enumFromInt(c.params[i]) else .single;
                    }
                },
                5, 6 => f.blink = true,
                7 => f.inverse = true,
                8 => f.hidden = true,
                9 => f.strike = true,
                21 => f.underline = .double,
                22 => {
                    f.bold = false;
                    f.dim = false;
                },
                23 => f.italic = false,
                24 => f.underline = .none,
                25 => f.blink = false,
                27 => f.inverse = false,
                28 => f.hidden = false,
                29 => f.strike = false,
                30...37 => pen.fg = .indexed(@intCast(p - 30)),
                38 => if (extendedColor(c, &i)) |v| {
                    pen.fg = v;
                },
                39 => pen.fg = .{},
                40...47 => pen.bg = .indexed(@intCast(p - 40)),
                48 => if (extendedColor(c, &i)) |v| {
                    pen.bg = v;
                },
                49 => pen.bg = .{},
                53 => f.overline = true,
                55 => f.overline = false,
                58 => if (extendedColor(c, &i)) |v| {
                    t.cur.extra.underline_color = v;
                    t.updateExtra();
                },
                59 => {
                    t.cur.extra.underline_color = .{};
                    t.updateExtra();
                },
                90...97 => pen.fg = .indexed(@intCast(p - 90 + 8)),
                100...107 => pen.bg = .indexed(@intCast(p - 100 + 8)),
                else => {},
            }
            // Skip sub-parameters of attributes that do not take any.
            if (has_sub) while (c.isSub(i + 1)) {
                i += 1;
            };
        }
    }

    fn resetPen(t: *Terminal) void {
        t.cur.pen = .{};
        t.cur.extra.underline_color = .{};
        if (t.cur.extra.link != 0) t.updateExtra();
    }

    /// Parses `5;n`, `2;r;g;b` and their colon forms after 38, 48 or 58.
    fn extendedColor(c: Csi, i: *usize) ?Color {
        const colon = c.isSub(i.* + 1);
        var end = i.* + 1;
        if (colon) {
            while (c.isSub(end)) end += 1;
        } else end = c.params.len;
        const a = c.params[i.* + 1 .. @max(end, i.* + 1)];
        if (a.len == 0) return null;
        switch (a[0]) {
            5 => {
                if (a.len < 2) {
                    i.* += a.len;
                    return null;
                }
                i.* += 2;
                return if (a[1] < 256) .indexed(@intCast(a[1])) else null;
            },
            2 => {
                // The colon form may carry a colour space id before r:g:b.
                const s: usize = if (colon and a.len >= 5) 2 else 1;
                if (a.len < s + 3) {
                    i.* += a.len;
                    return null;
                }
                i.* += s + 3;
                const v = a[s..][0..3];
                if (v[0] > 255 or v[1] > 255 or v[2] > 255) return null;
                return .rgb(@intCast(v[0]), @intCast(v[1]), @intCast(v[2]));
            },
            else => return null,
        }
    }

    pub fn osc(t: *Terminal, data: []const u8) void {
        const sep = std.mem.findScalar(u8, data, ';') orelse data.len;
        const code = std.fmt.parseInt(u16, data[0..sep], 10) catch return;
        const arg = if (sep < data.len) data[sep + 1 ..] else "";
        switch (code) {
            0, 2 => {
                t.setText(&t.title, arg);
                t.events.title = true;
            },
            4 => {
                var it = std.mem.splitScalar(u8, arg, ';');
                while (it.next()) |idx| {
                    const spec = it.next() orelse return;
                    const i = std.fmt.parseInt(u8, idx, 10) catch continue;
                    if (std.mem.eql(u8, spec, "?")) {
                        const v = t.colors.table[i];
                        t.send("\x1b]4;{d};rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1b\\", .{ i, v.r, v.r, v.g, v.g, v.b, v.b });
                    } else if (palette.parse(spec)) |v| {
                        t.colors.table[i] = v;
                        t.palette_gen +%= 1;
                        t.events.colors = true;
                    }
                }
            },
            7 => {
                t.setText(&t.cwd, arg);
                t.events.cwd = true;
            },
            8 => {
                if (!t.features.osc8) return;
                const s = std.mem.findScalar(u8, arg, ';') orelse return;
                t.cur.extra.link = t.internLink(arg[s + 1 ..]);
                t.updateExtra();
            },
            9 => {
                if (std.mem.startsWith(u8, arg, "4;")) {
                    if (!t.features.progress_bar) return;
                    var it = std.mem.splitScalar(u8, arg[2..], ';');
                    const st_s = it.next() orelse return;
                    const st_v = std.fmt.parseInt(u8, st_s, 10) catch return;
                    const st: ProgressState = if (st_v <= 4) @enumFromInt(st_v) else .hidden;
                    var val: u8 = t.progress.value;
                    if (it.next()) |pr_s| {
                        if (pr_s.len > 0) val = @intCast(@min(100, std.fmt.parseInt(u16, pr_s, 10) catch 0));
                    } else if (st == .hidden) {
                        val = 0;
                    }
                    t.progress = .{ .state = st, .value = val };
                    t.events.progress = true;
                } else {
                    if (!t.features.osc9) return;
                    t.setText(&t.notification.title, "zterm");
                    t.setText(&t.notification.body, arg);
                    t.notification.urgency = 1;
                    t.notification.chunk_open = false;
                    t.events.notification = true;
                }
            },
            99 => if (t.features.osc99) t.handleOsc99(arg),
            777 => {
                if (!t.features.osc777) return;
                if (std.mem.startsWith(u8, arg, "notify;")) {
                    const rest = arg["notify;".len..];
                    const s = std.mem.findScalar(u8, rest, ';');
                    if (s) |idx| {
                        t.setText(&t.notification.title, rest[0..idx]);
                        t.setText(&t.notification.body, rest[idx + 1 ..]);
                    } else {
                        t.setText(&t.notification.title, rest);
                        t.notification.body.clearRetainingCapacity();
                    }
                    t.notification.urgency = 1;
                    t.notification.chunk_open = false;
                    t.events.notification = true;
                }
            },
            10, 11, 12 => {
                var it = std.mem.splitScalar(u8, arg, ';');
                var which = code;
                while (it.next()) |spec| : (which += 1) t.dynamicColor(which, spec);
            },
            52 => {
                const s = std.mem.findScalar(u8, arg, ';') orelse return;
                const body = arg[s + 1 ..];
                if (std.mem.eql(u8, body, "?")) {
                    if (t.features.osc52 == .only_paste or t.features.osc52 == .copy_paste) {
                        t.events.clipboard_get = true;
                    }
                    return;
                }
                if (t.features.osc52 != .only_copy and t.features.osc52 != .copy_paste) return;
                const dec = std.base64.standard.Decoder;
                const n = dec.calcSizeForSlice(body) catch return;
                t.clipboard.resize(t.gpa, n) catch return;
                dec.decode(t.clipboard.items, body) catch {
                    t.clipboard.clearRetainingCapacity();
                    return;
                };
                t.events.clipboard_set = true;
            },
            104 => {
                if (arg.len == 0) t.colors.table = t.base_colors.table;
                var it = std.mem.splitScalar(u8, arg, ';');
                while (it.next()) |idx| {
                    const i = std.fmt.parseInt(u8, idx, 10) catch continue;
                    t.colors.table[i] = t.base_colors.table[i];
                }
                t.palette_gen +%= 1;
                t.events.colors = true;
            },
            110 => {
                t.colors.fg = t.base_colors.fg;
                t.palette_gen +%= 1;
            },
            111 => {
                t.colors.bg = t.base_colors.bg;
                t.palette_gen +%= 1;
            },
            112 => {
                t.colors.cursor = t.base_colors.cursor;
                t.palette_gen +%= 1;
            },
            133 => if (t.features.shell_integration and arg.len > 0) {
                const row = t.screen().row(t.cur.pos.y);
                switch (arg[0]) {
                    'A' => row.mark = .prompt,
                    'B' => if (row.mark != .prompt) {
                        row.mark = .command;
                    },
                    'C' => {
                        row.mark = .output;
                        t.events.cmd_started = true;
                    },
                    'D' => {
                        if (row.mark == .none) row.mark = .done;
                        if (arg.len > 2 and arg[1] == ';') {
                            const end = std.mem.findScalar(u8, arg[2..], ';') orelse arg[2..].len;
                            t.last_exit_code = std.fmt.parseInt(i32, arg[2..][0..end], 10) catch null;
                        } else {
                            t.last_exit_code = null;
                        }
                        t.events.cmd_finished = true;
                    },
                    else => {},
                }
            },
            else => {},
        }
        if (code >= 110 and code <= 112) t.events.colors = true;
    }

    fn dynamicColor(t: *Terminal, which: u16, spec: []const u8) void {
        if (std.mem.eql(u8, spec, "?")) {
            const v = switch (which) {
                10 => t.colors.fg,
                11 => t.colors.bg,
                12 => t.colors.cursor orelse t.colors.fg,
                else => return,
            };
            t.send("\x1b]{d};rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1b\\", .{ which, v.r, v.r, v.g, v.g, v.b, v.b });
            return;
        }
        const v = palette.parse(spec) orelse return;
        switch (which) {
            10 => t.colors.fg = v,
            11 => t.colors.bg = v,
            12 => t.colors.cursor = v,
            else => return,
        }
        t.palette_gen +%= 1;
        t.events.colors = true;
    }

    fn collectDeadLinks(t: *Terminal) void {
        const nlinks = t.links.items.len;
        if (nlinks == 0) return;
        const nextras = t.extras.list.items.len;
        const used_links = t.gpa.alloc(bool, nlinks) catch return;
        defer t.gpa.free(used_links);
        @memset(used_links, false);
        const used_extras = t.gpa.alloc(bool, nextras) catch return;
        defer t.gpa.free(used_extras);
        @memset(used_extras, false);

        for ([_]*const grid.Grid{ &t.main, &t.alt }) |g| {
            for (0..g.len) |ri| {
                const row = g.abs(ri);
                const end = @min(row.used, row.cells.len);
                for (row.cells[0..end]) |c| {
                    if (c.extra != 0 and c.extra <= nextras) {
                        used_extras[c.extra - 1] = true;
                    }
                }
            }
        }
        for (used_extras, 0..) |marked, ei| {
            if (!marked) continue;
            const lid = t.extras.list.items[ei].link;
            if (lid != 0 and lid <= nlinks) used_links[lid - 1] = true;
        }
        for ([_]u32{ t.cur.extra.link, t.saved[0].extra.link, t.saved[1].extra.link }) |lid| {
            if (lid != 0 and lid <= nlinks) used_links[lid - 1] = true;
        }

        for (t.links.items, 0..) |*slot, li| {
            if (used_links[li]) continue;
            if (slot.*) |url| {
                _ = t.link_ids.remove(url);
                t.gpa.free(url);
                slot.* = null;
                t.free_link_ids.append(t.gpa, @intCast(li + 1)) catch {};
            }
        }
    }

    fn internLink(t: *Terminal, uri: []const u8) u32 {
        if (uri.len == 0 or uri.len > 8192) return 0;
        if (t.link_ids.get(uri)) |id| return id;
        if (t.free_link_ids.items.len == 0 and t.links.items.len >= link_gc_threshold) {
            t.collectDeadLinks();
        }
        if (t.free_link_ids.items.len > 0) {
            const id = t.free_link_ids.pop().?;
            const own = t.gpa.dupe(u8, uri) catch {
                t.free_link_ids.append(t.gpa, id) catch {};
                return 0;
            };
            t.links.items[id - 1] = own;
            t.link_ids.put(t.gpa, own, id) catch {};
            return id;
        }
        if (t.links.items.len >= link_hard_cap) return 0;
        const own = t.gpa.dupe(u8, uri) catch return 0;
        t.links.append(t.gpa, own) catch {
            t.gpa.free(own);
            return 0;
        };
        const id: u32 = @intCast(t.links.items.len);
        // On failure the link still works, it is just not deduplicated.
        t.link_ids.put(t.gpa, own, id) catch {};
        return id;
    }

    fn handleOsc99(t: *Terminal, arg: []const u8) void {
        const semi = std.mem.findScalar(u8, arg, ';') orelse return;
        const meta = arg[0..semi];
        const raw_payload = arg[semi + 1 ..];
        var part: []const u8 = "title";
        var encoded = false;
        var done = true;
        var urgency: u8 = t.notification.urgency;
        var it = std.mem.tokenizeScalar(u8, meta, ':');
        while (it.next()) |kv| {
            const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
            const k = kv[0..eq];
            const v = kv[eq + 1 ..];
            if (std.mem.eql(u8, k, "p")) {
                part = v;
            } else if (std.mem.eql(u8, k, "e")) {
                encoded = std.mem.eql(u8, v, "1");
            } else if (std.mem.eql(u8, k, "d")) {
                done = !std.mem.eql(u8, v, "0");
            } else if (std.mem.eql(u8, k, "u")) {
                urgency = @min(2, std.fmt.parseInt(u8, v, 10) catch 1);
            }
        }
        if (!t.notification.chunk_open) {
            t.notification.title.clearRetainingCapacity();
            t.notification.body.clearRetainingCapacity();
            t.notification.urgency = 1;
        }
        t.notification.urgency = urgency;
        var decoded_buf: []u8 = &.{};
        defer if (decoded_buf.len > 0) t.gpa.free(decoded_buf);
        const text = if (encoded) blk: {
            const dec = std.base64.standard.Decoder;
            const n = dec.calcSizeForSlice(raw_payload) catch return;
            decoded_buf = t.gpa.alloc(u8, n) catch return;
            dec.decode(decoded_buf, raw_payload) catch return;
            break :blk decoded_buf;
        } else raw_payload;

        if (std.mem.eql(u8, part, "body")) {
            if (t.notification.body.items.len + text.len <= 8192) t.notification.body.appendSlice(t.gpa, text) catch {};
        } else {
            if (t.notification.title.items.len + text.len <= 8192) t.notification.title.appendSlice(t.gpa, text) catch {};
        }
        t.notification.chunk_open = !done;
        if (done) t.events.notification = true;
    }

    pub fn dcs(t: *Terminal, data: []const u8) void {
        // Sixel sequence: optional digits/semicolons followed by 'q'.
        var i: usize = 0;
        while (i < data.len and ((data[i] >= '0' and data[i] <= '9') or data[i] == ';')) : (i += 1) {}
        if (i < data.len and data[i] == 'q') {
            if (!t.features.sixel) return;
            const g = t.screen();
            const row_id = g.evicted + g.history() + t.cur.pos.y;
            const adv = t.graphics.handleSixel(t.gpa, data, row_id, t.cur.pos.x);
            for (0..adv) |_| t.lineFeed();
            if (adv > 0) t.setCol(0);
            return;
        }
        // XTGETTCAP: DCS +q <hex-name>[;<hex-name>...] ST
        if (std.mem.startsWith(u8, data, "+q")) {
            var it = std.mem.splitScalar(u8, data[2..], ';');
            while (it.next()) |hex_name| {
                if (hex_name.len == 0) continue;
                if (std.ascii.eqlIgnoreCase(hex_name, "544e")) {
                    // TN = "zterm"
                    t.send("\x1bP1+r{s}=7a7465726d\x1b\\", .{hex_name});
                } else if (std.ascii.eqlIgnoreCase(hex_name, "524742") or std.ascii.eqlIgnoreCase(hex_name, "5463")) {
                    // RGB / Tc (truecolor supported)
                    t.send("\x1bP1+r{s}\x1b\\", .{hex_name});
                } else if (std.ascii.eqlIgnoreCase(hex_name, "696e646e")) {
                    // indn = "\x1b[%p1%dS"
                    t.send("\x1bP1+r{s}=1b5b257031256453\x1b\\", .{hex_name});
                } else {
                    t.send("\x1bP0+r{s}\x1b\\", .{hex_name});
                }
            }
            return;
        }
        // DECRQSS: report the setting named after "$q".
        if (!std.mem.startsWith(u8, data, "$q")) return;
        const q = data[2..];
        if (std.mem.eql(u8, q, "r")) {
            t.send("\x1bP1$r{d};{d}r\x1b\\", .{ t.top + 1, t.bot + 1 });
        } else if (std.mem.eql(u8, q, " q")) {
            const s = t.cursor_style orelse CursorStyle{};
            const v = @as(u8, @intFromEnum(s.shape)) * 2 + @as(u8, if (s.blink) 1 else 2);
            t.send("\x1bP1$r{d} q\x1b\\", .{v});
        } else t.send("\x1bP0$r\x1b\\", .{});
    }

    pub fn apc(t: *Terminal, data: []const u8) void {
        if (data.len > 0 and data[0] == 'G') {
            if (!t.features.kitty_graphics) return;
            const g = t.screen();
            const row_id = g.evicted + g.history() + t.cur.pos.y;
            const adv = t.graphics.handleKitty(t.gpa, data, row_id, t.cur.pos.x, &t.reply);
            for (0..adv) |_| t.lineFeed();
            if (adv > 0) t.setCol(0);
        }
    }
};