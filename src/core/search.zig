//! Incremental scrollback search with smart-case literal and lightweight regex support.
const std = @import("std");
const Grid = @import("grid.zig").Grid;
const rx = @import("regex.zig");
const Regex = rx.Regex;

pub const Direction = enum { forward, backward };
pub const MatchKind = enum { none, match, focused };

pub const Match = struct {
    /// Absolute row id (`Grid.evicted + index`).
    row: u64,
    start_x: usize,
    /// Exclusive column index.
    end_x: usize,
};

pub const Search = struct {
    active: bool = false,
    direction: Direction = .backward,
    /// Off: the query is always literal text.
    regex: bool = true,
    /// Ignore case unless the query has a capital letter. Off: case always matters.
    smart_case: bool = true,
    query: std.ArrayList(u8) = .empty,
    matches: std.ArrayList(Match) = .empty,
    current: ?usize = null,
    /// Incremented whenever visible match highlights change.
    gen: u64 = 0,

    pub fn deinit(s: *Search, gpa: std.mem.Allocator) void {
        s.query.deinit(gpa);
        s.matches.deinit(gpa);
    }

    pub fn clear(s: *Search) void {
        s.active = false;
        s.matches.clearRetainingCapacity();
        s.current = null;
        s.gen +%= 1;
    }

    pub fn setQuery(s: *Search, gpa: std.mem.Allocator, q: []const u8) !void {
        s.query.clearRetainingCapacity();
        try s.query.appendSlice(gpa, q);
    }

    pub fn pushByte(s: *Search, gpa: std.mem.Allocator, b: u8) !void {
        try s.query.append(gpa, b);
    }

    pub fn popChar(s: *Search) void {
        while (s.query.items.len > 0) {
            const last = s.query.pop().?;
            if (last & 0xc0 != 0x80) break;
        }
    }

    pub fn focused(s: *const Search) ?Match {
        const idx = s.current orelse return null;
        return if (idx < s.matches.items.len) s.matches.items[idx] else null;
    }

    /// Re-scans the entire grid and picks the match nearest to `focus_row`.
    /// Groups, `|`, classes and braces are common in code, so a query with only those is first
    /// searched literally, and as a regex when that finds nothing. An invalid regex is literal text.
    pub fn update(s: *Search, gpa: std.mem.Allocator, g: *const Grid, focus_row: u64) void {
        s.matches.clearRetainingCapacity();
        s.current = null;
        s.gen +%= 1;
        const q = s.query.items;
        if (q.len == 0) return;

        var case_sensitive = !s.smart_case;
        var has_regex = false;
        var maybe_regex = false;
        var k: usize = 0;
        while (k < q.len) {
            const d = rx.decode(q, k);
            k += d.len;
            if (rx.lower(d.cp) != d.cp) case_sensitive = true;
            if (!s.regex) continue;
            switch (d.cp) {
                '^', '$', '.', '*', '+', '?' => has_regex = true,
                '\\' => {
                    has_regex = true;
                    // The case of \D, \W and \S says nothing about the case of the text.
                    if (k < q.len and rx.isShorthand(q[k])) k += 1;
                },
                '(', '[', '{', '|' => maybe_regex = true,
                else => {},
            }
        }

        const regex: ?Regex = if (has_regex or maybe_regex) Regex.compile(q, case_sensitive) catch null else null;
        const re: ?*const Regex = if (regex) |*r| r else null;
        s.scan(gpa, g, q, case_sensitive, if (has_regex) re else null);
        if (s.matches.items.len == 0 and !has_regex and re != null) s.scan(gpa, g, q, case_sensitive, re);
        s.pickNearest(focus_row);
    }

    /// Collects matches of the literal `q`, or of `regex` when given.
    fn scan(s: *Search, gpa: std.mem.Allocator, g: *const Grid, q: []const u8, case_sensitive: bool, regex: ?*const Regex) void {
        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(gpa);
        var col_map: std.ArrayList(usize) = .empty;
        defer col_map.deinit(gpa);

        const max_matches = 20_000;
        for (0..g.len) |i| {
            if (s.matches.items.len >= max_matches) break;
            const r = g.abs(i);
            const n = @min(r.used, r.cells.len);
            if (n == 0) continue;

            line_buf.clearRetainingCapacity();
            col_map.clearRetainingCapacity();
            for (0..n) |x| {
                const c = r.cellAt(x);
                if (c.flags.tail or c.flags.filler) continue;
                const cp: u21 = if (c.cp == 0) ' ' else @intCast(c.cp);
                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &utf8) catch continue;
                const start_byte = line_buf.items.len;
                line_buf.appendSlice(gpa, utf8[0..len]) catch return;
                for (0..len) |_| col_map.append(gpa, x) catch return;
                _ = start_byte;
            }
            const text = line_buf.items;
            const row_id = g.evicted + i;

            if (regex == null) {
                var pos: usize = 0;
                while (pos + q.len <= text.len and s.matches.items.len < max_matches) {
                    const hit = findLiteral(text[pos..], q, case_sensitive) orelse break;
                    const s_byte = pos + hit;
                    const e_byte = s_byte + q.len - 1;
                    const sx = col_map.items[s_byte];
                    var ex = col_map.items[e_byte] + 1;
                    if (ex < g.cols and r.cellAt(ex).flags.tail) ex += 1;
                    s.matches.append(gpa, .{ .row = row_id, .start_x = sx, .end_x = ex }) catch return;
                    pos = s_byte + 1;
                }
            } else if (regex.?.contains(text)) {
                var pos: usize = 0;
                while (pos <= text.len and s.matches.items.len < max_matches) {
                    if (regex.?.matchAt(text, pos)) |end_byte| {
                        if (end_byte > pos) {
                            const sx = col_map.items[pos];
                            var ex = col_map.items[end_byte - 1] + 1;
                            if (ex < g.cols and r.cellAt(ex).flags.tail) ex += 1;
                            s.matches.append(gpa, .{ .row = row_id, .start_x = sx, .end_x = ex }) catch return;
                            pos = end_byte;
                            continue;
                        }
                    }
                    if (pos == text.len) break;
                    pos += 1;
                }
            }
        }
    }

    fn pickNearest(s: *Search, focus_row: u64) void {
        if (s.matches.items.len == 0) return;
        if (s.direction == .backward) {
            var best: usize = s.matches.items.len - 1;
            for (s.matches.items, 0..) |m, idx| {
                if (m.row <= focus_row) best = idx else break;
            }
            s.current = best;
        } else {
            var best: usize = 0;
            for (s.matches.items, 0..) |m, idx| {
                if (m.row >= focus_row) {
                    best = idx;
                    break;
                }
            }
            s.current = best;
        }
    }

    pub fn step(s: *Search, forward: bool) ?Match {
        if (s.matches.items.len == 0) return null;
        const len = s.matches.items.len;
        const cur = s.current orelse 0;
        s.current = if (forward) (cur + 1) % len else (cur + len - 1) % len;
        s.gen +%= 1;
        return s.matches.items[s.current.?];
    }

    pub fn rowHasMatch(s: *const Search, row_id: u64) bool {
        if (s.matches.items.len == 0) return false;
        const idx = lowerBound(s.matches.items, row_id);
        return idx < s.matches.items.len and s.matches.items[idx].row == row_id;
    }

    pub fn matchAt(s: *const Search, row_id: u64, x: usize) MatchKind {
        if (s.matches.items.len == 0) return .none;
        var idx = lowerBound(s.matches.items, row_id);
        var found = false;
        while (idx < s.matches.items.len and s.matches.items[idx].row == row_id) : (idx += 1) {
            const m = s.matches.items[idx];
            if (x >= m.start_x and x < m.end_x) {
                if (s.current != null and s.current.? == idx) return .focused;
                found = true;
            }
        }
        return if (found) .match else .none;
    }
};

fn lowerBound(items: []const Match, row_id: u64) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (items[mid].row < row_id) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn findLiteral(haystack: []const u8, needle: []const u8, case_sensitive: bool) ?usize {
    if (case_sensitive) return std.mem.find(u8, haystack, needle);
    if (needle.len == 0) return 0;
    const first = rx.lower(rx.decode(needle, 0).cp);
    var i: usize = 0;
    // Folding keeps the UTF-8 length, so both sides advance together.
    while (i + needle.len <= haystack.len) {
        const h = rx.decode(haystack, i);
        if (rx.lower(h.cp) == first and equalFolded(haystack[i..][0..needle.len], needle)) return i;
        i += h.len;
    }
    return null;
}

fn equalFolded(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    while (i < b.len) {
        const x = rx.decode(a, i);
        const y = rx.decode(b, i);
        if (x.len != y.len or rx.lower(x.cp) != rx.lower(y.cp)) return false;
        i += x.len;
    }
    return true;
}

test "smart-case literal and regex search" {
    const gpa = std.testing.allocator;
    const Terminal = @import("terminal.zig").Terminal;
    var t = try Terminal.init(gpa, 20, 4, 20);
    defer t.deinit();
    var p: @import("parser.zig").Parser = .{ .gpa = gpa };
    defer p.deinit();
    p.feed(&t, "Hello World\r\nerror: foo123\r\nERR: bar\r\nПривіт світ");

    var s: Search = .{};
    defer s.deinit(gpa);

    // Case-insensitive literal
    try s.setQuery(gpa, "hello");
    s.update(gpa, &t.main, 3);
    try std.testing.expectEqual(@as(usize, 1), s.matches.items.len);
    try std.testing.expectEqual(Match{ .row = 0, .start_x = 0, .end_x = 5 }, s.matches.items[0]);
    try std.testing.expectEqual(MatchKind.focused, s.matchAt(0, 2));

    // Case-sensitive when query has uppercase
    try s.setQuery(gpa, "ERR");
    s.update(gpa, &t.main, 3);
    try std.testing.expectEqual(@as(usize, 1), s.matches.items.len);
    try std.testing.expectEqual(@as(u64, 2), s.matches.items[0].row);

    // Regex subset
    try s.setQuery(gpa, "^error: foo.+");
    s.update(gpa, &t.main, 3);
    try std.testing.expectEqual(@as(usize, 1), s.matches.items.len);
    try std.testing.expectEqual(@as(u64, 1), s.matches.items[0].row);

    // UTF-8 Cyrillic literal
    try s.setQuery(gpa, "світ");
    s.update(gpa, &t.main, 3);
    try std.testing.expectEqual(@as(usize, 1), s.matches.items.len);
    try std.testing.expectEqual(Match{ .row = 3, .start_x = 7, .end_x = 11 }, s.matches.items[0]);

    // Character classes, negation, and shorthand escapes (\d, \w, \s)
    try std.testing.expectEqual(@as(?usize, 8), (try Regex.compile("[A-Z]+-[0-9]+", true)).matchAt("JIRA-123 ok", 0));
    try std.testing.expectEqual(@as(?usize, 5), (try Regex.compile("[^ \t]+", true)).matchAt("hello world", 0));
    try std.testing.expectEqual(@as(?usize, 3), (try Regex.compile("\\d+", true)).matchAt("429 done", 0));
    try std.testing.expectEqual(@as(?usize, 7), (try Regex.compile("\\w+", true)).matchAt("foo_bar!", 0));
    try std.testing.expectEqual(@as(?usize, null), (try Regex.compile("\\d+", true)).matchAt("abc", 0));

    // Regex over Cyrillic text maps back to the right columns.
    try s.setQuery(gpa, "[а-яі]+$");
    s.update(gpa, &t.main, 3);
    try std.testing.expectEqual(@as(usize, 1), s.matches.items.len);
    try std.testing.expectEqual(Match{ .row = 3, .start_x = 7, .end_x = 11 }, s.matches.items[0]);

    // Alternation without other operators works as a regex when there is no literal match.
    try s.setQuery(gpa, "(hello|error)");
    s.update(gpa, &t.main, 3);
    try std.testing.expectEqual(@as(usize, 2), s.matches.items.len);

    // Brackets in code are found literally, also when the regex is invalid.
    p.feed(&t, "\r\nf(a[0]) x.y(");
    try s.setQuery(gpa, "a[0]");
    s.update(gpa, &t.main, 4);
    try std.testing.expectEqual(@as(usize, 1), s.matches.items.len);
    try std.testing.expectEqual(@as(usize, 6), s.matches.items[0].end_x);
    try s.setQuery(gpa, "x.y(");
    s.update(gpa, &t.main, 4);
    try std.testing.expectEqual(@as(usize, 1), s.matches.items.len);

    // Smart case for Cyrillic, literal and regex.
    const cases = [_]struct { q: []const u8, regex: bool = true, smart: bool = true, n: usize }{
        .{ .q = "привіт", .n = 1 },
        .{ .q = "Привіт", .n = 1 },
        .{ .q = "ПРИВІТ", .n = 0 },
        .{ .q = "привіт.світ", .n = 1 },
        .{ .q = "привіт\\Wсвіт", .n = 1 },
        .{ .q = "привіт", .smart = false, .n = 0 },
        .{ .q = "Привіт", .smart = false, .n = 1 },
        .{ .q = "привіт.світ", .regex = false, .n = 0 },
        .{ .q = "(hello|error)", .regex = false, .n = 0 },
        .{ .q = "x.y(", .regex = false, .n = 1 },
    };
    for (cases) |k| {
        s.regex = k.regex;
        s.smart_case = k.smart;
        try s.setQuery(gpa, k.q);
        s.update(gpa, &t.main, 4);
        try std.testing.expectEqual(k.n, s.matches.items.len);
    }
}
