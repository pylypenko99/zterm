//! Active screen (L2-hot contiguous cells) plus compact FIFO scrollback chunks.
//! Scrolling rotates the small screen ring instead of copying cells.
const std = @import("std");
const cell_mod = @import("cell.zig");
const Cell = cell_mod.Cell;

pub const Mark = enum(u8) { none, prompt, command, output, done };

pub const Row = struct {
    cells: []Cell,
    /// The logical line continues on the next row.
    wrapped: bool = false,
    dirty: bool = true,
    /// Every cell from this column on is a default cell, so clearing can skip it.
    used: usize = 0,
    /// Shell integration (OSC 133).
    mark: Mark = .none,
    /// True if any cell in this row is part of a wide character.
    has_wide: bool = false,

    pub inline fn cellAt(r: *const Row, x: usize) Cell {
        return if (x < r.cells.len) r.cells[x] else .{};
    }

    pub fn touch(r: *Row, end: usize) void {
        r.used = @max(r.used, end);
    }

    /// Resets the row to `blank` cells and clears its attributes.
    fn clear(r: *Row, blank: Cell) void {
        if (blank.isDefault()) {
            if (r.used == 0) {
                r.wrapped = false;
                r.dirty = true;
                r.mark = .none;
                r.has_wide = false;
                return;
            }
            if (r.used == 1) {
                r.cells[0] = blank;
            } else {
                // Measured: clearing a mostly used row whole is faster than clearing a part of it.
                @memset(if (r.used * 2 > r.cells.len) r.cells else r.cells[0..r.used], blank);
            }
            r.* = .{ .cells = r.cells };
        } else {
            @memset(r.cells, blank);
            r.* = .{ .cells = r.cells, .used = r.cells.len };
        }
    }
};

pub const Pos = struct { x: usize = 0, y: usize = 0 };

const Chunk = struct {
    data: []Cell,
    used: usize = 0,
    rows: usize = 0,
};

pub const Grid = struct {
    gpa: std.mem.Allocator,
    cols: usize,
    lines: usize,
    max_history: usize,
    /// Power-of-two ring holding the active screen rows.
    screen_ring: []Row,
    screen_head: usize = 0,
    /// Single contiguous allocation backing all active screen rows.
    screen_cells: []Cell,
    /// Power-of-two ring holding scrollback row descriptors (lazy).
    hist_ring: []Row = &.{},
    hist_head: usize = 0,
    hist_len: usize = 0,
    /// Power-of-two ring holding compact scrollback cell chunks (lazy).
    chunks: []Chunk = &.{},
    chunk_head: usize = 0,
    chunk_len: usize = 0,
    /// Recycled chunk to avoid alloc/free churn in steady-state scrolling.
    spare_chunk: ?[]Cell = null,
    /// Total rows currently in history + active screen (`hist_len + lines`).
    len: usize = 0,
    /// Rows dropped from the top so far: `evicted + index` identifies a row for its lifetime.
    evicted: u64 = 0,

    const chunk_cells: usize = 16384;

    pub fn init(gpa: std.mem.Allocator, cols_in: usize, lines_in: usize, max_history: usize) !Grid {
        const cols = @max(cols_in, 2);
        const lines = @max(lines_in, 1);
        const ring = try gpa.alloc(Row, try std.math.ceilPowerOfTwo(usize, lines + 1));
        errdefer gpa.free(ring);
        const cells = try gpa.alloc(Cell, lines * cols);
        errdefer gpa.free(cells);
        @memset(cells, .{});
        for (0..lines) |i| {
            ring[i] = .{ .cells = cells[i * cols ..][0..cols] };
        }
        return .{
            .gpa = gpa,
            .cols = cols,
            .lines = lines,
            .max_history = max_history,
            .screen_ring = ring,
            .screen_cells = cells,
            .len = lines,
        };
    }

    pub fn deinit(g: *Grid) void {
        if (g.chunks.len > 0) {
            const mask = g.chunks.len - 1;
            for (0..g.chunk_len) |i| {
                g.gpa.free(g.chunks[(g.chunk_head + i) & mask].data);
            }
            g.gpa.free(g.chunks);
        }
        if (g.spare_chunk) |s| g.gpa.free(s);
        if (g.hist_ring.len > 0) g.gpa.free(g.hist_ring);
        g.gpa.free(g.screen_cells);
        g.gpa.free(g.screen_ring);
    }

    pub inline fn history(g: *const Grid) usize {
        return g.hist_len;
    }

    /// Row by index inside the active screen.
    pub inline fn row(g: *const Grid, y: usize) *Row {
        return &g.screen_ring[(g.screen_head + y) & (g.screen_ring.len - 1)];
    }

    /// Row by index from the oldest scrollback line.
    pub inline fn abs(g: *const Grid, i: usize) *Row {
        if (i < g.hist_len) return &g.hist_ring[(g.hist_head + i) & (g.hist_ring.len - 1)];
        return g.row(i - g.hist_len);
    }

    fn allocChunk(g: *Grid, min_len: usize) ![]Cell {
        if (g.spare_chunk) |s| {
            g.spare_chunk = null;
            if (s.len >= min_len) return s;
            g.gpa.free(s);
        }
        return g.gpa.alloc(Cell, min_len);
    }

    fn releaseChunk(g: *Grid, data: []Cell) void {
        if (g.spare_chunk == null) {
            g.spare_chunk = data;
        } else {
            g.gpa.free(data);
        }
    }

    fn ensureHistRing(g: *Grid) !void {
        if (g.hist_len < g.hist_ring.len) return;
        const new_cap = if (g.hist_ring.len == 0)
            try std.math.ceilPowerOfTwo(usize, @min(@max(g.max_history, 1), 64))
        else
            g.hist_ring.len * 2;
        const bigger = try g.gpa.alloc(Row, new_cap);
        if (g.hist_len > 0) {
            const mask = g.hist_ring.len - 1;
            for (0..g.hist_len) |i| bigger[i] = g.hist_ring[(g.hist_head + i) & mask];
        }
        if (g.hist_ring.len > 0) g.gpa.free(g.hist_ring);
        g.hist_ring = bigger;
        g.hist_head = 0;
    }

    fn ensureChunkRing(g: *Grid) !void {
        if (g.chunk_len < g.chunks.len) return;
        const new_cap = if (g.chunks.len == 0) 8 else g.chunks.len * 2;
        const bigger = try g.gpa.alloc(Chunk, new_cap);
        if (g.chunk_len > 0) {
            const mask = g.chunks.len - 1;
            for (0..g.chunk_len) |i| bigger[i] = g.chunks[(g.chunk_head + i) & mask];
        }
        if (g.chunks.len > 0) g.gpa.free(g.chunks);
        g.chunks = bigger;
        g.chunk_head = 0;
    }

    fn evictOldest(g: *Grid) void {
        const hmask = g.hist_ring.len - 1;
        const old = g.hist_ring[g.hist_head];
        g.hist_head = (g.hist_head + 1) & hmask;
        g.hist_len -= 1;
        g.evicted += 1;
        g.len = g.hist_len + g.lines;
        if (old.cells.len > 0) {
            const cmask = g.chunks.len - 1;
            const head_chunk = &g.chunks[g.chunk_head];
            std.debug.assert(@intFromPtr(old.cells.ptr) >= @intFromPtr(head_chunk.data.ptr));
            std.debug.assert(@intFromPtr(old.cells.ptr) + old.cells.len * @sizeOf(Cell) <= @intFromPtr(head_chunk.data.ptr) + head_chunk.data.len * @sizeOf(Cell));
            head_chunk.rows -= 1;
            if (head_chunk.rows == 0) {
                const data = head_chunk.data;
                g.chunk_head = (g.chunk_head + 1) & cmask;
                g.chunk_len -= 1;
                g.releaseChunk(data);
            }
        }
    }

    fn pushHistory(g: *Grid, r: Row) !void {
        const at_cap = g.hist_len == g.max_history;
        if (at_cap) g.evictOldest();
        try g.ensureHistRing();
        const n = @min(r.used, r.cells.len);
        var stored: []Cell = &.{};
        if (n > 0) {
            const cmask = g.chunks.len -% 1;
            const need_new = g.chunk_len == 0 or blk: {
                const t = &g.chunks[(g.chunk_head + g.chunk_len - 1) & cmask];
                break :blk (t.data.len - t.used) < n;
            };
            if (need_new) {
                try g.ensureChunkRing();
                const data = try g.allocChunk(@max(g.cols, chunk_cells));
                const idx = (g.chunk_head + g.chunk_len) & (g.chunks.len - 1);
                g.chunks[idx] = .{ .data = data };
                g.chunk_len += 1;
            }
            const tail = &g.chunks[(g.chunk_head + g.chunk_len - 1) & (g.chunks.len - 1)];
            stored = tail.data[tail.used..][0..n];
            @memcpy(stored, r.cells[0..n]);
            tail.used += n;
            tail.rows += 1;
        }
        const hidx = (g.hist_head + g.hist_len) & (g.hist_ring.len - 1);
        g.hist_ring[hidx] = .{
            .cells = stored,
            .wrapped = r.wrapped,
            .dirty = false,
            .used = n,
            .mark = r.mark,
            .has_wide = r.has_wide,
        };
        g.hist_len += 1;
        g.len = g.hist_len + g.lines;
    }

    pub fn clearRow(g: *Grid, y: usize, blank: Cell) void {
        g.row(y).clear(blank);
    }

    /// Rotates rows top..=bot up by `count` without touching history.
    /// Chooses the smaller side (outside vs inside the region).
    fn rotateRegionUp(g: *Grid, top: usize, bot: usize, count: usize, blank: Cell) void {
        const ring = g.screen_ring;
        const mask = ring.len - 1;
        const outside = top + (g.lines - 1 - bot);
        const inside = bot - top;
        if (outside < inside) {
            for (0..count) |_| {
                const head = g.screen_head;
                var recycled = ring[(head + top) & mask];
                var y = g.lines - 1;
                while (y > bot) : (y -= 1) {
                    ring[(head + y + 1) & mask] = ring[(head + y) & mask];
                }
                y = top;
                while (y > 0) : (y -= 1) {
                    ring[(head + y) & mask] = ring[(head + y - 1) & mask];
                }
                g.screen_head = (head + 1) & mask;
                recycled.clear(blank);
                ring[(g.screen_head + bot) & mask] = recycled;
            }
        } else {
            for (0..count) |_| {
                const head = g.screen_head;
                const start = (head + top) & mask;
                var recycled = ring[start];
                if (start + inside < ring.len) {
                    std.mem.copyForwards(Row, ring[start .. start + inside], ring[start + 1 .. start + 1 + inside]);
                } else {
                    for (top..bot) |y| {
                        ring[(head + y) & mask] = ring[(head + y + 1) & mask];
                    }
                }
                recycled.clear(blank);
                ring[(head + bot) & mask] = recycled;
            }
        }
    }

    /// Rotates rows top..=bot down by `count` without touching history.
    /// Chooses the smaller side (outside vs inside the region).
    fn rotateRegionDown(g: *Grid, top: usize, bot: usize, count: usize, blank: Cell) void {
        const ring = g.screen_ring;
        const mask = ring.len - 1;
        const outside = top + (g.lines - 1 - bot);
        const inside = bot - top;
        if (outside < inside) {
            for (0..count) |_| {
                const head = g.screen_head;
                var recycled = ring[(head + bot) & mask];
                for (0..top) |y| {
                    ring[(head +% y -% 1) & mask] = ring[(head + y) & mask];
                }
                for (bot + 1..g.lines) |y| {
                    ring[(head + y - 1) & mask] = ring[(head + y) & mask];
                }
                g.screen_head = (head -% 1) & mask;
                recycled.clear(blank);
                ring[(g.screen_head + top) & mask] = recycled;
            }
        } else {
            for (0..count) |_| {
                const head = g.screen_head;
                const start = (head + top) & mask;
                var recycled = ring[(head + bot) & mask];
                if (start + inside < ring.len) {
                    std.mem.copyBackwards(Row, ring[start + 1 .. start + 1 + inside], ring[start .. start + inside]);
                } else {
                    var y = bot;
                    while (y > top) : (y -= 1) {
                        ring[(head + y) & mask] = ring[(head + y - 1) & mask];
                    }
                }
                recycled.clear(blank);
                ring[start] = recycled;
            }
        }
    }

    /// Fast steady-state scroll for 1 default-blank full-screen line when scrollback is at cap.
    inline fn scrollUpOneDefaultAtCap(g: *Grid) void {
        const hmask = g.hist_ring.len - 1;
        const old = g.hist_ring[g.hist_head];
        g.hist_head = (g.hist_head + 1) & hmask;
        g.evicted += 1;
        if (old.cells.len > 0) {
            const cmask = g.chunks.len - 1;
            const head_chunk = &g.chunks[g.chunk_head];
            std.debug.assert(@intFromPtr(old.cells.ptr) >= @intFromPtr(head_chunk.data.ptr));
            std.debug.assert(@intFromPtr(old.cells.ptr) + old.cells.len * @sizeOf(Cell) <= @intFromPtr(head_chunk.data.ptr) + head_chunk.data.len * @sizeOf(Cell));
            head_chunk.rows -= 1;
            if (head_chunk.rows == 0) {
                const data = head_chunk.data;
                g.chunk_head = (g.chunk_head + 1) & cmask;
                g.chunk_len -= 1;
                g.releaseChunk(data);
            }
        }

        const rmask = g.screen_ring.len - 1;
        const head = g.screen_head;
        var recycled = g.screen_ring[head];
        const n = @min(recycled.used, recycled.cells.len);
        var stored: []Cell = &.{};
        if (n > 0) {
            const cmask = g.chunks.len -% 1;
            const need_new = g.chunk_len == 0 or blk: {
                const t = &g.chunks[(g.chunk_head + g.chunk_len - 1) & cmask];
                break :blk (t.data.len - t.used) < n;
            };
            if (need_new) {
                g.ensureChunkRing() catch {
                    recycled.clear(.{});
                    g.screen_head = (head + 1) & rmask;
                    g.screen_ring[(g.screen_head + g.lines - 1) & rmask] = recycled;
                    g.hist_ring[(g.hist_head + g.hist_len - 1) & hmask] = .{ .cells = &.{} };
                    return;
                };
                const data = g.allocChunk(@max(g.cols, chunk_cells)) catch {
                    recycled.clear(.{});
                    g.screen_head = (head + 1) & rmask;
                    g.screen_ring[(g.screen_head + g.lines - 1) & rmask] = recycled;
                    g.hist_ring[(g.hist_head + g.hist_len - 1) & hmask] = .{ .cells = &.{} };
                    return;
                };
                const idx = (g.chunk_head + g.chunk_len) & (g.chunks.len - 1);
                g.chunks[idx] = .{ .data = data };
                g.chunk_len += 1;
            }
            const tail = &g.chunks[(g.chunk_head + g.chunk_len - 1) & (g.chunks.len - 1)];
            if (n == 1) {
                stored = tail.data[tail.used..][0..1];
                stored[0] = recycled.cells[0];
            } else {
                stored = tail.data[tail.used..][0..n];
                @memcpy(stored, recycled.cells[0..n]);
            }
            tail.used += n;
            tail.rows += 1;
        }
        g.hist_ring[(g.hist_head + g.hist_len - 1) & hmask] = .{
            .cells = stored,
            .wrapped = recycled.wrapped,
            .dirty = false,
            .used = n,
            .mark = recycled.mark,
            .has_wide = recycled.has_wide,
        };
        if (n == 1) {
            recycled.cells[0] = .{};
            recycled = .{ .cells = recycled.cells };
        } else {
            recycled.clear(.{});
        }
        g.screen_head = (head + 1) & rmask;
        g.screen_ring[(g.screen_head + g.lines - 1) & rmask] = recycled;
    }

    /// Scrolls rows top..=bot up. Lines leaving the top of the screen enter history.
    pub fn scrollUp(g: *Grid, top: usize, bot: usize, count: usize, blank: Cell) void {
        if (top == 0 and bot == g.lines - 1 and count == 1 and blank.isDefault() and g.max_history > 0 and g.hist_len == g.max_history) {
            g.scrollUpOneDefaultAtCap();
            return;
        }
        const n = @min(count, bot - top + 1);
        if (top == 0) {
            const ring = g.screen_ring;
            const mask = ring.len - 1;
            for (0..n) |_| {
                const head = g.screen_head;
                var recycled = ring[head];
                if (g.max_history > 0) {
                    g.pushHistory(recycled) catch {
                        g.evicted += 1;
                    };
                } else {
                    g.evicted += 1;
                }
                if (bot < g.lines - 1) {
                    var y = g.lines - 1;
                    while (y > bot) : (y -= 1) {
                        ring[(head + y + 1) & mask] = ring[(head + y) & mask];
                    }
                }
                g.screen_head = (head + 1) & mask;
                recycled.clear(blank);
                ring[(g.screen_head + bot) & mask] = recycled;
            }
        } else {
            g.rotateRegionUp(top, bot, n, blank);
        }
    }

    /// Removes rows at `top`, pulling the rest of the region up. Never touches history.
    pub fn deleteLines(g: *Grid, top: usize, bot: usize, count: usize, blank: Cell) void {
        const n = @min(count, bot - top + 1);
        g.rotateRegionUp(top, bot, n, blank);
    }

    pub fn scrollDown(g: *Grid, top: usize, bot: usize, count: usize, blank: Cell) void {
        const n = @min(count, bot - top + 1);
        g.rotateRegionDown(top, bot, n, blank);
    }

    pub fn clearHistory(g: *Grid) void {
        const old = g.hist_len;
        if (g.chunks.len > 0) {
            const cmask = g.chunks.len - 1;
            for (0..g.chunk_len) |i| {
                g.releaseChunk(g.chunks[(g.chunk_head + i) & cmask].data);
            }
        }
        g.chunk_head = 0;
        g.chunk_len = 0;
        g.hist_head = 0;
        g.hist_len = 0;
        g.evicted += old;
        g.len = g.lines;
    }

    pub fn contentLen(r: *const Row) usize {
        var n = r.cells.len;
        while (n > 0 and r.cells[n - 1].isEmpty()) n -= 1;
        return n;
    }

    /// Finds the nearest row marked as a shell prompt (OSC 133 A) from `from_abs`.
    pub fn findPrompt(g: *const Grid, from_abs: usize, forward: bool) ?usize {
        if (g.len == 0) return null;
        if (forward) {
            var i = from_abs +| 1;
            while (i < g.len) : (i += 1) {
                if (g.abs(i).mark == .prompt) return i;
            }
        } else {
            var i = @min(from_abs, g.len);
            while (i > 0) {
                i -= 1;
                if (g.abs(i).mark == .prompt) return i;
            }
        }
        return null;
    }

    /// Returns `[start_abs, end_abs)` for the most recent command's output (OSC 133).
    pub fn lastCommandOutputRange(g: *const Grid) ?[2]usize {
        if (g.len == 0) return null;
        // Prefer explicit OSC 133 C (.output) marker.
        var i = g.len;
        while (i > 0) {
            i -= 1;
            if (g.abs(i).mark == .output) {
                var end = i + 1;
                while (end < g.len) : (end += 1) {
                    const m = g.abs(end).mark;
                    if (m == .prompt or m == .done) break;
                }
                while (end > i + 1 and contentLen(g.abs(end - 1)) == 0) end -= 1;
                return .{ i, end };
            }
        }
        // Fallback: lines between the previous two prompt marks.
        const last_p = g.findPrompt(g.len, false) orelse return null;
        const prev_p = g.findPrompt(last_p, false) orelse return null;
        const start = prev_p + 1;
        if (start >= last_p) return null;
        var end = last_p;
        while (end > start and contentLen(g.abs(end - 1)) == 0) end -= 1;
        return if (end > start) .{ start, end } else null;
    }

    /// Extracts UTF-8 text (including combining marks) across `[start_abs, end_abs)`.
    pub fn extractRangeText(
        g: *const Grid,
        extras: *const cell_mod.Extras,
        start_abs: usize,
        end_abs: usize,
        gpa: std.mem.Allocator,
        out: *std.ArrayList(u8),
    ) !void {
        const hi = @min(end_abs, g.len);
        if (start_abs >= hi) return;
        var r = start_abs;
        while (r < hi) : (r += 1) {
            const row_ptr = g.abs(r);
            const n = if (row_ptr.wrapped) g.cols else contentLen(row_ptr);
            var utf8: [4]u8 = undefined;
            for (0..n) |x| {
                const c = row_ptr.cellAt(x);
                if (c.flags.tail or c.flags.filler) continue;
                const cp: u21 = if (c.cp == 0) ' ' else @intCast(c.cp);
                const len = std.unicode.utf8Encode(cp, &utf8) catch continue;
                try out.appendSlice(gpa, utf8[0..len]);
                if (c.extra != 0) for (extras.get(c.extra).combining) |m| {
                    if (m == 0) break;
                    const mlen = std.unicode.utf8Encode(@intCast(m), &utf8) catch continue;
                    try out.appendSlice(gpa, utf8[0..mlen]);
                };
            }
            if (!row_ptr.wrapped and r + 1 < hi) try out.append(gpa, '\n');
        }
    }

    /// Resizes, rewrapping logical lines when `reflow` is set. `cur` follows its cell.
    pub fn resize(g: *Grid, cols_in: usize, lines_in: usize, cur: *Pos, reflow: bool) !void {
        const cols = @max(cols_in, 2);
        const lines = @max(lines_in, 1);
        if (cols == g.cols and lines == g.lines) return;

        var out = try Grid.init(g.gpa, cols, lines, g.max_history);
        errdefer out.deinit();
        out.evicted = g.evicted;

        const cur_abs = g.history() + cur.y;
        var last = g.len - 1;
        while (last > cur_abs and contentLen(g.abs(last)) == 0) last -= 1;

        var filled: usize = 1;
        var cur_id: u64 = 0;
        var cur_x: usize = 0;
        var ox: usize = 0;

        const advanceRow = struct {
            fn f(o: *Grid, fl: *usize, ls: usize) void {
                if (fl.* < ls) {
                    fl.* += 1;
                } else {
                    o.scrollUp(0, ls - 1, 1, .{});
                }
            }
        }.f;

        for (0..last + 1) |i| {
            const src = g.abs(i);
            const is_cur = i == cur_abs;
            const joined = reflow and src.wrapped;
            var n = if (joined) g.cols else contentLen(src);
            if (is_cur) n = @max(n, @min(cur.x + 1, g.cols));
            if (ox == 0) out.row(filled - 1).mark = src.mark;

            for (0..n) |x| {
                const c = src.cellAt(x);
                if (is_cur and x == cur.x) {
                    cur_id = out.evicted + out.hist_len + filled - 1;
                    cur_x = @min(ox, cols - 1);
                }
                if (c.flags.tail or c.flags.filler) continue;
                const w: usize = if (c.flags.wide) 2 else 1;
                if (ox + w > cols) {
                    if (!reflow) break;
                    const r = out.row(filled - 1);
                    r.wrapped = true;
                    if (ox < cols) r.cells[ox].flags.filler = true;
                    r.used = cols;
                    advanceRow(&out, &filled, lines);
                    ox = 0;
                    if (is_cur and x == cur.x) {
                        cur_id = out.evicted + out.hist_len + filled - 1;
                        cur_x = 0;
                    }
                }
                const dst_row = out.row(filled - 1);
                const dst = dst_row.cells;
                dst[ox] = c;
                if (w == 2) {
                    dst_row.has_wide = true;
                    dst[ox + 1] = c;
                    dst[ox + 1].cp = 0;
                    dst[ox + 1].flags.wide = false;
                    dst[ox + 1].flags.tail = true;
                }
                ox += w;
                dst_row.touch(ox);
            }
            if (is_cur and cur.x >= n) {
                cur_id = out.evicted + out.hist_len + filled - 1;
                cur_x = @min(cur.x, cols - 1);
            }
            if (!joined and i != last) {
                advanceRow(&out, &filled, lines);
                ox = 0;
            }
        }

        const screen_top = out.evicted + out.history();
        cur.* = .{ .x = cur_x, .y = @intCast(@min(cur_id -| screen_top, lines - 1)) };
        g.deinit();
        g.* = out;
    }
};
