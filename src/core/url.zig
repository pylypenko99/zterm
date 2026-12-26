//! Detects clickable URLs across wrapped logical lines (both OSC 8 and plain text)
//! and collects visible URL hints for keyboard launching.
const std = @import("std");
const Terminal = @import("terminal.zig").Terminal;
const Grid = @import("grid.zig").Grid;
const Point = @import("selection.zig").Point;

pub const hint_labels = "asdfjklewcmpghruioqvbnxyz";

pub const Span = struct {
    /// Inclusive start cell.
    start: Point,
    /// Inclusive end cell.
    end: Point,

    pub fn contains(s: Span, row: u64, x: usize) bool {
        if (row < s.start.row or row > s.end.row) return false;
        if (row == s.start.row and x < s.start.x) return false;
        if (row == s.end.row and x > s.end.x) return false;
        return true;
    }

    pub fn intersectsRow(s: Span, row: u64) bool {
        return row >= s.start.row and row <= s.end.row;
    }
};

pub const Hint = struct {
    label: u8,
    span: Span,
};

pub const VisibleHit = struct {
    label: u8,
    span: Span,
    uri: []u8,
};

pub fn isAllowedScheme(uri: []const u8) bool {
    for ([_][]const u8{ "https://", "http://", "mailto:" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(uri, scheme)) return true;
    }
    return false;
}

fn isDelimiter(b: u8) bool {
    return switch (b) {
        ' ', '\t', '(', '[', '{', '<', '\'', '"', '`', ',', ';', '=', ':' => true,
        else => false,
    };
}

fn isUrlByte(b: u8) bool {
    if (b >= 0x80) return true; // UTF-8 IRI characters (e.g. Cyrillic)
    if (b < 0x21 or b > 0x7e) return false;
    return switch (b) {
        '<', '>', '"', '`' => false,
        else => true,
    };
}

fn matchPrefix(s: []const u8) ?usize {
    for ([_][]const u8{ "https://", "http://", "mailto:", "www." }) |p| {
        if (std.ascii.startsWithIgnoreCase(s, p)) return p.len;
    }
    return null;
}

fn countChar(s: []const u8, ch: u8) usize {
    var n: usize = 0;
    for (s) |b| if (b == ch) {
        n += 1;
    };
    return n;
}

fn trimUrlEnd(raw: []const u8) []const u8 {
    var s = raw;
    while (s.len > 0) {
        const last = s[s.len - 1];
        switch (last) {
            '.', ',', ';', ':', '!', '?', '\'', '"', '`', '*', '~' => s = s[0 .. s.len - 1],
            ')' => if (countChar(s, ')') > countChar(s, '(')) {
                s = s[0 .. s.len - 1];
            } else break,
            ']' => if (countChar(s, ']') > countChar(s, '[')) {
                s = s[0 .. s.len - 1];
            } else break,
            '}' => if (countChar(s, '}') > countChar(s, '{')) {
                s = s[0 .. s.len - 1];
            } else break,
            else => break,
        }
    }
    return s;
}

pub const LogicalLine = struct {
    text: std.ArrayList(u8) = .empty,
    map: std.ArrayList(Point) = .empty,
    start_row: usize,
    end_row: usize,

    pub fn deinit(l: *LogicalLine, gpa: std.mem.Allocator) void {
        l.text.deinit(gpa);
        l.map.deinit(gpa);
    }
};

pub fn buildLogicalLine(gpa: std.mem.Allocator, g: *const Grid, row_abs: usize) !LogicalLine {
    var start = row_abs;
    var steps: usize = 0;
    while (start > 0 and steps < 64 and g.abs(start - 1).wrapped) {
        start -= 1;
        steps += 1;
    }
    var end = row_abs;
    steps = 0;
    while (end + 1 < g.len and steps < 64 and g.abs(end).wrapped) {
        end += 1;
        steps += 1;
    }

    var ll: LogicalLine = .{ .start_row = start, .end_row = end };
    errdefer ll.deinit(gpa);

    var r = start;
    while (r <= end) : (r += 1) {
        const row = g.abs(r);
        const row_id = g.evicted + r;
        const limit = if (row.wrapped) g.cols else @min(row.used, row.cells.len);
        for (0..limit) |x| {
            const c = row.cellAt(x);
            if (c.flags.tail or c.flags.filler) continue;
            const cp: u21 = if (c.cp == 0) ' ' else @intCast(c.cp);
            var utf8: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &utf8) catch continue;
            try ll.text.appendSlice(gpa, utf8[0..len]);
            for (0..len) |_| try ll.map.append(gpa, .{ .row = row_id, .x = x });
        }
    }
    return ll;
}

pub const PlainMatch = struct {
    byte_start: usize,
    byte_end: usize,
    span: Span,
    is_www: bool,
};

pub fn scanPlainMatches(gpa: std.mem.Allocator, ll: *const LogicalLine, out: *std.ArrayList(PlainMatch)) !void {
    const s = ll.text.items;
    var i: usize = 0;
    while (i < s.len) {
        const ok_prev = (i == 0) or isDelimiter(s[i - 1]);
        if (ok_prev) if (matchPrefix(s[i..])) |plen| {
            const is_www = std.ascii.startsWithIgnoreCase(s[i..], "www.");
            var j = i + plen;
            while (j < s.len and isUrlByte(s[j])) : (j += 1) {}
            const trimmed = trimUrlEnd(s[i..j]);
            if (trimmed.len > plen) {
                const end_b = i + trimmed.len;
                try out.append(gpa, .{
                    .byte_start = i,
                    .byte_end = end_b,
                    .span = .{ .start = ll.map.items[i], .end = ll.map.items[end_b - 1] },
                    .is_www = is_www,
                });
                i = end_b;
                continue;
            }
        };
        i += 1;
    }
}

pub fn expandOsc8Span(t: *Terminal, g: *const Grid, p: Point, link_id: u32) Span {
    var start = p;
    while (true) {
        if (start.x > 0) {
            const prev_x = start.x - 1;
            const row = g.abs(@intCast(start.row - g.evicted));
            if (t.extras.get(row.cellAt(prev_x).extra).link == link_id) {
                start.x = prev_x;
                continue;
            }
            break;
        }
        if (start.row > g.evicted) {
            const prev_abs: usize = @intCast(start.row - g.evicted - 1);
            const prev_row = g.abs(prev_abs);
            if (prev_row.wrapped and t.extras.get(prev_row.cellAt(g.cols - 1).extra).link == link_id) {
                start.row -= 1;
                start.x = g.cols - 1;
                continue;
            }
        }
        break;
    }

    var end = p;
    while (true) {
        const cur_abs: usize = @intCast(end.row - g.evicted);
        const cur_row = g.abs(cur_abs);
        if (end.x + 1 < g.cols) {
            const next_x = end.x + 1;
            if (t.extras.get(cur_row.cellAt(next_x).extra).link == link_id) {
                end.x = next_x;
                continue;
            }
            break;
        }
        if (cur_row.wrapped and cur_abs + 1 < g.len) {
            const next_row = g.abs(cur_abs + 1);
            if (t.extras.get(next_row.cellAt(0).extra).link == link_id) {
                end.row += 1;
                end.x = 0;
                continue;
            }
        }
        break;
    }
    return .{ .start = start, .end = end };
}

pub fn writeNormalizedUri(gpa: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8, is_www: bool) !void {
    out.clearRetainingCapacity();
    if (is_www) try out.appendSlice(gpa, "https://");
    try out.appendSlice(gpa, raw);
}

/// Detects an OSC 8 or plain-text (possibly line-wrapped) URL at cell `p`.
pub fn detectAt(gpa: std.mem.Allocator, t: *Terminal, p: Point, uri_out: *std.ArrayList(u8)) ?Span {
    uri_out.clearRetainingCapacity();
    const g = t.screen();
    if (p.row < g.evicted or p.row >= g.evicted + g.len) return null;
    const row_abs: usize = @intCast(p.row - g.evicted);
    const row = g.abs(row_abs);
    const cell = row.cellAt(p.x);

    // 1. Explicit OSC 8 hyperlink
    const link_id = t.extras.get(cell.extra).link;
    if (link_id != 0) {
        if (t.linkUri(link_id)) |uri| {
            uri_out.appendSlice(gpa, uri) catch return null;
            return expandOsc8Span(t, g, p, link_id);
        }
    }

    // 2. Plain-text URL across wrapped logical line
    var ll = buildLogicalLine(gpa, g, row_abs) catch return null;
    defer ll.deinit(gpa);

    var target_byte: ?usize = null;
    for (ll.map.items, 0..) |mp, idx| {
        if (mp.row == p.row and mp.x == p.x) {
            target_byte = idx;
            break;
        }
    }
    const tb = target_byte orelse return null;

    var matches: std.ArrayList(PlainMatch) = .empty;
    defer matches.deinit(gpa);
    scanPlainMatches(gpa, &ll, &matches) catch return null;

    for (matches.items) |m| {
        if (tb >= m.byte_start and tb < m.byte_end) {
            writeNormalizedUri(gpa, uri_out, ll.text.items[m.byte_start..m.byte_end], m.is_www) catch return null;
            return m.span;
        }
    }
    return null;
}

pub fn clearVisibleHits(gpa: std.mem.Allocator, list: *std.ArrayList(VisibleHit)) void {
    for (list.items) |h| gpa.free(h.uri);
    list.clearRetainingCapacity();
}

/// Collects all unique visible URLs (OSC 8 and plain-text wrapped) with jump labels.
pub fn collectVisible(
    gpa: std.mem.Allocator,
    t: *Terminal,
    first_abs: usize,
    lines: usize,
    out: *std.ArrayList(VisibleHit),
) !void {
    clearVisibleHits(gpa, out);
    const g = t.screen();
    if (first_abs >= g.len) return;
    const end_abs = @min(first_abs + lines, g.len);

    var r = first_abs;
    while (r < end_abs and out.items.len < hint_labels.len) {
        var ll = try buildLogicalLine(gpa, g, r);
        defer ll.deinit(gpa);

        // OSC 8 spans intersecting this logical line
        var lr = ll.start_row;
        while (lr <= ll.end_row and out.items.len < hint_labels.len) : (lr += 1) {
            const row = g.abs(lr);
            const row_id = g.evicted + lr;
            const limit = @min(row.used, row.cells.len);
            var x: usize = 0;
            while (x < limit and out.items.len < hint_labels.len) : (x += 1) {
                const link_id = t.extras.get(row.cellAt(x).extra).link;
                if (link_id == 0) continue;
                const uri = t.linkUri(link_id) orelse continue;
                if (!isAllowedScheme(uri)) continue;
                const span = expandOsc8Span(t, g, .{ .row = row_id, .x = x }, link_id);
                if (!hasSpan(out.items, span.start)) {
                    try out.append(gpa, .{
                        .label = hint_labels[out.items.len],
                        .span = span,
                        .uri = try gpa.dupe(u8, uri),
                    });
                }
                if (span.end.row == row_id) x = span.end.x;
            }
        }

        // Plain-text URLs in this logical line
        var matches: std.ArrayList(PlainMatch) = .empty;
        defer matches.deinit(gpa);
        try scanPlainMatches(gpa, &ll, &matches);
        for (matches.items) |m| {
            if (out.items.len >= hint_labels.len) break;
            var uri_buf: std.ArrayList(u8) = .empty;
            defer uri_buf.deinit(gpa);
            try writeNormalizedUri(gpa, &uri_buf, ll.text.items[m.byte_start..m.byte_end], m.is_www);
            if (!isAllowedScheme(uri_buf.items)) continue;
            if (hasSpan(out.items, m.span.start)) continue;
            try out.append(gpa, .{
                .label = hint_labels[out.items.len],
                .span = m.span,
                .uri = try gpa.dupe(u8, uri_buf.items),
            });
        }

        r = ll.end_row + 1;
    }
}

fn hasSpan(items: []const VisibleHit, start: Point) bool {
    for (items) |it| {
        if (it.span.start.row == start.row and it.span.start.x == start.x) return true;
    }
    return false;
}

test "wrapped plain-text URLs, punctuation, parens, www, Cyrillic IRI, and OSC 8" {
    const gpa = std.testing.allocator;
    const Parser = @import("parser.zig").Parser;
    var t = try Terminal.init(gpa, 30, 10, 20);
    defer t.deinit();
    var p: Parser = .{ .gpa = gpa };
    defer p.deinit();

    // Long URL wrapping across 3 rows (cols = 30)
    const long_url = "https://example.com/very/long/path/with/query?token=abcdef1234567890&foo=bar&baz=qux";
    p.feed(&t, long_url);
    p.feed(&t, "\r\n");

    var uri: std.ArrayList(u8) = .empty;
    defer uri.deinit(gpa);

    // Click on row 0, row 1, and row 2 -> all resolve to the full wrapped URL
    for ([_]Point{ .{ .row = 0, .x = 2 }, .{ .row = 1, .x = 10 }, .{ .row = 2, .x = 5 } }) |pt| {
        const span = detectAt(gpa, &t, pt, &uri) orelse return error.ExpectedUrl;
        try std.testing.expectEqualStrings(long_url, uri.items);
        try std.testing.expectEqual(@as(u64, 0), span.start.row);
        try std.testing.expectEqual(@as(u64, 2), span.end.row);
    }

    // Balanced parentheses inside wrapping parens + trailing punctuation
    p.feed(&t, "(https://en.wikipedia.org/wiki/Zig_(language)). ");
    const wiki_span = detectAt(gpa, &t, .{ .row = 3, .x = 5 }, &uri) orelse return error.ExpectedUrl;
    try std.testing.expectEqualStrings("https://en.wikipedia.org/wiki/Zig_(language)", uri.items);
    try std.testing.expect(wiki_span.contains(3, 5));

    // www. prefix normalized to https://
    p.feed(&t, "\r\nwww.example.com/docs,");
    _ = detectAt(gpa, &t, .{ .row = 5, .x = 2 }, &uri) orelse return error.ExpectedUrl;
    try std.testing.expectEqualStrings("https://www.example.com/docs", uri.items);

    // Cyrillic UTF-8 URL
    p.feed(&t, "\r\nhttps://uk.wikipedia.org/wiki/Київ");
    _ = detectAt(gpa, &t, .{ .row = 6, .x = 2 }, &uri) orelse return error.ExpectedUrl;
    try std.testing.expectEqualStrings("https://uk.wikipedia.org/wiki/Київ", uri.items);

    // OSC 8 hyperlink (Київ URL wrapped across rows 6..7 -> OSC 8 sits on row 8)
    p.feed(&t, "\r\n\x1b]8;;https://osc8.example/page\x07click here\x1b]8;;\x07");
    const osc_span = detectAt(gpa, &t, .{ .row = 8, .x = 3 }, &uri) orelse return error.ExpectedUrl;
    try std.testing.expectEqualStrings("https://osc8.example/page", uri.items);
    try std.testing.expectEqual(@as(usize, 0), osc_span.start.x);
    try std.testing.expectEqual(@as(usize, 9), osc_span.end.x);

    // collectVisible collects all 5 URLs with unique labels
    var hits: std.ArrayList(VisibleHit) = .empty;
    defer hits.deinit(gpa);
    defer clearVisibleHits(gpa, &hits);
    try collectVisible(gpa, &t, 0, 10, &hits);
    try std.testing.expectEqual(@as(usize, 5), hits.items.len);
    try std.testing.expectEqual(@as(u8, 'a'), hits.items[0].label);
    try std.testing.expectEqualStrings(long_url, hits.items[0].uri);
    try std.testing.expectEqual(@as(u8, 's'), hits.items[1].label);

    // Dangerous schemes blocked
    try std.testing.expect(!isAllowedScheme("file:///etc/passwd"));
    try std.testing.expect(isAllowedScheme("https://example.com"));
}
