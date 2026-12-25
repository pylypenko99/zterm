//! Screen plus scrollback, stored as one ring of rows. Scrolling never copies cells.
const std = @import("std");
const Cell = @import("cell.zig").Cell;

pub const Mark = enum(u8) { none, prompt, command, output };

pub const Row = struct {
    cells: []Cell,
    /// The logical line continues on the next row.
    wrapped: bool = false,
    dirty: bool = true,
    /// Every cell from this column on is a default cell, so clearing can skip it.
    used: usize = 0,
    /// Shell integration (OSC 133).
    mark: Mark = .none,

    pub fn touch(r: *Row, end: usize) void {
        r.used = @max(r.used, end);
    }

    /// Resets the row to `blank` cells and clears its attributes.
    fn clear(r: *Row, blank: Cell) void {
        if (blank.isDefault()) {
            // Measured: clearing a mostly used row whole is about twice as fast as clearing a part of it.
            @memset(if (r.used * 2 > r.cells.len) r.cells else r.cells[0..r.used], blank);
            r.* = .{ .cells = r.cells };
        } else {
            @memset(r.cells, blank);
            r.* = .{ .cells = r.cells, .used = r.cells.len };
        }
    }
};

pub const Pos = struct { x: usize = 0, y: usize = 0 };

pub const Grid = struct {
    gpa: std.mem.Allocator,
    cols: usize,
    lines: usize,
    max_history: usize,
    /// Power-of-two sized.
    ring: []Row,
    head: usize = 0,
    len: usize = 0,
    /// Rows dropped from the top so far: `evicted + index` identifies a row for its lifetime.
    evicted: u64 = 0,
    slabs: std.ArrayList([]Cell) = .empty,
    slab_used: usize = 0,
    spare: std.ArrayList([]Cell) = .empty,

    const slab_rows = 64;

    pub fn init(gpa: std.mem.Allocator, cols: usize, lines: usize, max_history: usize) !Grid {
        var g = try initEmpty(gpa, cols, lines, max_history);
        errdefer g.deinit();
        for (0..g.lines) |_| try g.push(.{});
        return g;
    }

    fn initEmpty(gpa: std.mem.Allocator, cols: usize, lines: usize, max_history: usize) !Grid {
        const l = @max(lines, 1);
        return .{
            .gpa = gpa,
            .cols = @max(cols, 2),
            .lines = l,
            .max_history = max_history,
            .ring = try gpa.alloc(Row, try std.math.ceilPowerOfTwo(usize, l + 1)),
        };
    }

    pub fn deinit(g: *Grid) void {
        for (g.slabs.items) |s| g.gpa.free(s);
        g.slabs.deinit(g.gpa);
        g.spare.deinit(g.gpa);
        g.gpa.free(g.ring);
    }

    pub fn history(g: *const Grid) usize {
        return g.len - g.lines;
    }

    /// Row by index from the oldest scrollback line.
    pub inline fn abs(g: *const Grid, i: usize) *Row {
        return &g.ring[(g.head + i) & (g.ring.len - 1)];
    }

    /// Row by index inside the active screen.
    pub inline fn row(g: *const Grid, y: usize) *Row {
        return g.abs(g.len - g.lines + y);
    }

    fn allocCells(g: *Grid) ![]Cell {
        if (g.spare.pop()) |c| return c;
        if (g.slabs.items.len == 0 or g.slab_used == slab_rows) {
            const s = try g.gpa.alloc(Cell, g.cols * slab_rows);
            errdefer g.gpa.free(s);
            try g.slabs.append(g.gpa, s);
            g.slab_used = 0;
        }
        const s = g.slabs.items[g.slabs.items.len - 1];
        defer g.slab_used += 1;
        return s[g.slab_used * g.cols ..][0..g.cols];
    }

    /// Appends a blank row at the bottom, recycling the oldest one when history is full.
    fn push(g: *Grid, blank: Cell) !void {
        if (g.len >= g.lines + g.max_history) {
            var old = g.abs(0).*;
            g.head = (g.head + 1) & (g.ring.len - 1);
            g.evicted += 1;
            old.clear(blank);
            g.abs(g.len - 1).* = old;
            return;
        }
        if (g.len == g.ring.len) {
            const bigger = try g.gpa.alloc(Row, g.ring.len * 2);
            for (0..g.len) |i| bigger[i] = g.abs(i).*;
            g.gpa.free(g.ring);
            g.ring = bigger;
            g.head = 0;
        }
        const cells = try g.allocCells();
        @memset(cells, blank);
        g.len += 1;
        g.abs(g.len - 1).* = .{ .cells = cells, .used = if (blank.isDefault()) 0 else cells.len };
    }

    pub fn clearRow(g: *Grid, y: usize, blank: Cell) void {
        g.row(y).clear(blank);
    }

    fn swap(g: *Grid, a: usize, b: usize) void {
        std.mem.swap(Row, g.row(a), g.row(b));
        g.row(a).dirty = true;
        g.row(b).dirty = true;
    }

    /// Scrolls rows top..=bot up. Lines leaving the top of the screen enter history.
    pub fn scrollUp(g: *Grid, top: usize, bot: usize, count: usize, blank: Cell) void {
        const n = @min(count, bot - top + 1);
        for (0..n) |_| {
            if (top == 0) {
                if (g.push(blank)) |_| {
                    // Rows below the region must stay where they were.
                    var y = g.lines - 1;
                    while (y > bot) : (y -= 1) g.swap(y, y - 1);
                    continue;
                } else |_| {}
            }
            for (top..bot) |y| g.swap(y, y + 1);
            g.clearRow(bot, blank);
        }
    }

    /// Removes rows at `top`, pulling the rest of the region up. Never touches history.
    pub fn deleteLines(g: *Grid, top: usize, bot: usize, count: usize, blank: Cell) void {
        for (0..@min(count, bot - top + 1)) |_| {
            for (top..bot) |y| g.swap(y, y + 1);
            g.clearRow(bot, blank);
        }
    }

    pub fn scrollDown(g: *Grid, top: usize, bot: usize, count: usize, blank: Cell) void {
        const n = @min(count, bot - top + 1);
        for (0..n) |_| {
            var y = bot;
            while (y > top) : (y -= 1) g.swap(y, y - 1);
            g.clearRow(top, blank);
        }
    }

    pub fn clearHistory(g: *Grid) void {
        const n = g.history();
        // On allocation failure the cells simply stay owned by their slab.
        for (0..n) |i| g.spare.append(g.gpa, g.abs(i).cells) catch break;
        g.head = (g.head + n) & (g.ring.len - 1);
        g.len -= n;
        g.evicted += n;
    }

    pub fn contentLen(r: *const Row) usize {
        var n = r.cells.len;
        while (n > 0 and r.cells[n - 1].isEmpty()) n -= 1;
        return n;
    }

    /// Resizes, rewrapping logical lines when `reflow` is set. `cur` follows its cell.
    pub fn resize(g: *Grid, cols_in: usize, lines_in: usize, cur: *Pos, reflow: bool) !void {
        const cols = @max(cols_in, 2);
        const lines = @max(lines_in, 1);
        if (cols == g.cols and lines == g.lines) return;

        var out = try initEmpty(g.gpa, cols, lines, g.max_history);
        errdefer out.deinit();
        out.evicted = g.evicted;

        const cur_abs = g.history() + cur.y;
        var last = g.len - 1;
        while (last > cur_abs and contentLen(g.abs(last)) == 0) last -= 1;

        var cur_id: u64 = 0;
        var cur_x: usize = 0;
        var ox: usize = 0;
        try out.push(.{});
        for (0..last + 1) |i| {
            const src = g.abs(i);
            const is_cur = i == cur_abs;
            const joined = reflow and src.wrapped;
            var n = if (joined) g.cols else contentLen(src);
            if (is_cur) n = @max(n, @min(cur.x + 1, g.cols));
            if (ox == 0) out.abs(out.len - 1).mark = src.mark;

            for (src.cells[0..n], 0..) |c, x| {
                if (is_cur and x == cur.x) {
                    cur_id = out.evicted + out.len - 1;
                    cur_x = @min(ox, cols - 1);
                }
                if (c.flags.tail or c.flags.filler) continue;
                const w: usize = if (c.flags.wide) 2 else 1;
                if (ox + w > cols) {
                    if (!reflow) break;
                    const r = out.abs(out.len - 1);
                    r.wrapped = true;
                    if (ox < cols) r.cells[ox].flags.filler = true;
                    r.used = cols;
                    try out.push(.{});
                    ox = 0;
                    if (is_cur and x == cur.x) {
                        cur_id = out.evicted + out.len - 1;
                        cur_x = 0;
                    }
                }
                const dst = out.abs(out.len - 1).cells;
                dst[ox] = c;
                if (w == 2) {
                    dst[ox + 1] = c;
                    dst[ox + 1].cp = 0;
                    dst[ox + 1].flags.wide = false;
                    dst[ox + 1].flags.tail = true;
                }
                ox += w;
                out.abs(out.len - 1).touch(ox);
            }
            if (is_cur and cur.x >= n) {
                cur_id = out.evicted + out.len - 1;
                cur_x = @min(cur.x, cols - 1);
            }
            if (!joined and i != last) {
                try out.push(.{});
                ox = 0;
            }
        }
        while (out.len < lines) try out.push(.{});

        const screen_top = out.evicted + out.history();
        cur.* = .{ .x = cur_x, .y = @intCast(@min(cur_id -| screen_top, lines - 1)) };
        g.deinit();
        g.* = out;
    }
};