//! Text selection. Rows are identified by `Grid.evicted + index`, so it survives scrolling.
const std = @import("std");
const Grid = @import("grid.zig").Grid;
const Cell = @import("cell.zig").Cell;
const Extras = @import("cell.zig").Extras;

pub const Point = struct {
    row: u64,
    x: usize,

    fn before(a: Point, b: Point) bool {
        return a.row < b.row or (a.row == b.row and a.x < b.x);
    }
};

pub const Kind = enum { simple, word, line, block };

pub const default_separators = ",\u{2502}`|:\"' ()[]{}<>\t";

pub const Selection = struct {
    kind: Kind,
    anchor: Point,
    /// Resolved inclusive range.
    start: Point,
    end: Point,

    pub fn init(g: *const Grid, kind: Kind, p: Point, separators: []const u8) Selection {
        var s: Selection = .{ .kind = kind, .anchor = p, .start = p, .end = p };
        s.update(g, p, separators);
        return s;
    }

    /// Moves the free end of the selection to `p`.
    pub fn update(s: *Selection, g: *const Grid, p: Point, separators: []const u8) void {
        const swap = p.before(s.anchor);
        s.start = if (swap) p else s.anchor;
        s.end = if (swap) s.anchor else p;
        switch (s.kind) {
            .simple => {},
            .block => {
                s.start.x = @min(s.anchor.x, p.x);
                s.end.x = @max(s.anchor.x, p.x);
            },
            .word => {
                s.start = wordEdge(g, s.start, separators, false);
                s.end = wordEdge(g, s.end, separators, true);
            },
            .line => {
                s.start.x = 0;
                s.end.x = g.cols - 1;
                while (s.start.row > g.evicted and wrapped(g, s.start.row - 1)) s.start.row -= 1;
                while (s.end.row + 1 < g.evicted + g.len and wrapped(g, s.end.row)) s.end.row += 1;
            },
        }
    }

    fn wrapped(g: *const Grid, row: u64) bool {
        return row >= g.evicted and row < g.evicted + g.len and g.abs(@intCast(row - g.evicted)).wrapped;
    }

    fn isSeparator(c: Cell, separators: []const u8) bool {
        if (c.flags.tail) return false;
        if (c.cp == 0) return true;
        var it = std.unicode.Utf8View.initUnchecked(separators).iterator();
        while (it.nextCodepoint()) |s| if (s == c.cp) return true;
        return false;
    }

    /// Extends a point to the edge of its word, following wrapped lines.
    fn wordEdge(g: *const Grid, from: Point, separators: []const u8, forward: bool) Point {
        var p = from;
        if (p.row < g.evicted or p.row >= g.evicted + g.len) return p;
        if (isSeparator(g.abs(@intCast(p.row - g.evicted)).cellAt(p.x), separators)) return p;
        while (true) {
            var n = p;
            if (forward) {
                n.x += 1;
                if (n.x == g.cols) {
                    if (!wrapped(g, p.row) or p.row + 1 >= g.evicted + g.len) return p;
                    n = .{ .row = p.row + 1, .x = 0 };
                }
            } else if (n.x == 0) {
                if (p.row == g.evicted or !wrapped(g, p.row - 1)) return p;
                n = .{ .row = p.row - 1, .x = g.cols - 1 };
            } else n.x -= 1;
            if (isSeparator(g.abs(@intCast(n.row - g.evicted)).cellAt(n.x), separators)) return p;
            p = n;
        }
    }

    pub fn contains(s: *const Selection, row: u64, x: usize) bool {
        if (row < s.start.row or row > s.end.row) return false;
        if (s.kind == .block) return x >= s.start.x and x <= s.end.x;
        return (row > s.start.row or x >= s.start.x) and (row < s.end.row or x <= s.end.x);
    }

    /// Appends the selected text as UTF-8. Wrapped rows are joined without a line break.
    pub fn text(s: *const Selection, gpa: std.mem.Allocator, g: *const Grid, extras: *const Extras, out: *std.ArrayList(u8)) !void {
        var row = @max(s.start.row, g.evicted);
        while (row <= s.end.row and row < g.evicted + g.len) : (row += 1) {
            const r = g.abs(@intCast(row - g.evicted));
            const from = if (s.kind == .block or row == s.start.row) s.start.x else 0;
            const to = if (s.kind == .block or row == s.end.row) @min(s.end.x + 1, r.cells.len) else r.cells.len;
            const line_start = out.items.len;
            if (from < to) for (r.cells[from..to]) |cell| {
                if (cell.flags.tail or cell.flags.filler) continue;
                try encode(gpa, if (cell.cp == 0) ' ' else cell.cp, out);
                if (cell.extra != 0) for (extras.get(cell.extra).combining) |m| {
                    if (m == 0) break;
                    try encode(gpa, m, out);
                };
            };
            if (r.wrapped and s.kind != .block and to == r.cells.len) continue;
            while (out.items.len > line_start and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
            if (row != s.end.row) try out.append(gpa, '\n');
        }
    }

    fn encode(gpa: std.mem.Allocator, cp: u32, out: *std.ArrayList(u8)) !void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(cp), &buf) catch return;
        try out.appendSlice(gpa, buf[0..n]);
    }
};

test "word, line and block selections" {
    const gpa = std.testing.allocator;
    const Terminal = @import("terminal.zig").Terminal;
    var t = try Terminal.init(gpa, 10, 4, 10);
    defer t.deinit();
    var p: @import("parser.zig").Parser = .{ .gpa = gpa };
    defer p.deinit();
    p.feed(&t, "ab (hello_world) x\r\n12345\r\n67890");
    const Case = struct { Kind, Point, Point, []const u8 };
    for ([_]Case{
        .{ .word, .{ .row = 0, .x = 5 }, .{ .row = 0, .x = 5 }, "hello_world" },
        .{ .line, .{ .row = 1, .x = 0 }, .{ .row = 1, .x = 0 }, "ab (hello_world) x" },
        .{ .simple, .{ .row = 2, .x = 3 }, .{ .row = 1, .x = 7 }, "x\n1234" },
        .{ .block, .{ .row = 3, .x = 3 }, .{ .row = 2, .x = 1 }, "234\n789" },
    }) |c| {
        var s = Selection.init(&t.main, c[0], c[1], default_separators);
        s.update(&t.main, c[2], default_separators);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try s.text(gpa, &t.main, &t.extras, &out);
        try std.testing.expectEqualStrings(c[3], out.items);
    }
}