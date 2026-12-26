//! Incremental scrollback search with smart-case literal and lightweight regex support.
const std = @import("std");
const Grid = @import("grid.zig").Grid;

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
    pub fn update(s: *Search, gpa: std.mem.Allocator, g: *const Grid, focus_row: u64) void {
        s.matches.clearRetainingCapacity();
        s.current = null;
        s.gen +%= 1;
        const q = s.query.items;
        if (q.len == 0) return;

        var case_sensitive = false;
        var has_regex = false;
        for (q) |b| {
            if (b >= 'A' and b <= 'Z') case_sensitive = true;
            switch (b) {
                '^', '$', '.', '*', '+', '?', '\\' => has_regex = true,
                else => {},
            }
        }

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

            if (!has_regex) {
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
            } else {
                var pos: usize = 0;
                const anchored_start = q[0] == '^';
                while (pos <= text.len and s.matches.items.len < max_matches) {
                    if (anchored_start and pos > 0) break;
                    if (matchRegexAt(text, pos, q, case_sensitive)) |end_byte| {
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

inline fn eqByte(a: u8, b: u8, case_sensitive: bool) bool {
    if (case_sensitive) return a == b;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

fn findLiteral(haystack: []const u8, needle: []const u8, case_sensitive: bool) ?usize {
    if (case_sensitive) return std.mem.find(u8, haystack, needle);
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const first = std.ascii.toLower(needle[0]);
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.toLower(haystack[i]) != first) continue;
        var ok = true;
        for (needle[1..], 1..) |nb, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(nb)) {
                ok = false;
                break;
            }
        }
        if (ok) return i;
    }
    return null;
}

const Atom = union(enum) {
    any,
    byte: u8,
    class: struct { body: []const u8, negated: bool },
    shorthand: u8,
};

fn matchAtom(text: []const u8, pos: usize, atom: Atom, case_sensitive: bool) ?usize {
    if (pos >= text.len) return null;
    const b = text[pos];
    return switch (atom) {
        .any => blk: {
            const len = std.unicode.utf8ByteSequenceLength(b) catch 1;
            break :blk @min(pos + len, text.len);
        },
        .byte => |target| if (eqByte(b, target, case_sensitive)) pos + 1 else null,
        .shorthand => |kind| blk: {
            const ok = switch (kind) {
                'd' => std.ascii.isDigit(b),
                'D' => !std.ascii.isDigit(b),
                'w' => std.ascii.isAlphanumeric(b) or b == '_',
                'W' => !(std.ascii.isAlphanumeric(b) or b == '_'),
                's' => std.ascii.isWhitespace(b),
                'S' => !std.ascii.isWhitespace(b),
                else => eqByte(b, kind, case_sensitive),
            };
            break :blk if (ok) pos + 1 else null;
        },
        .class => |cl| blk: {
            var matched = false;
            var i: usize = 0;
            const body = cl.body;
            while (i < body.len) {
                var lo = body[i];
                if (lo == '\\' and i + 1 < body.len) {
                    lo = body[i + 1];
                    i += 2;
                } else {
                    i += 1;
                }
                if (i + 1 < body.len and body[i] == '-') {
                    var hi = body[i + 1];
                    if (hi == '\\' and i + 2 < body.len) {
                        hi = body[i + 2];
                        i += 3;
                    } else {
                        i += 2;
                    }
                    const cb = if (case_sensitive) b else std.ascii.toLower(b);
                    const clo = if (case_sensitive) lo else std.ascii.toLower(lo);
                    const chi = if (case_sensitive) hi else std.ascii.toLower(hi);
                    if (cb >= clo and cb <= chi) matched = true;
                } else {
                    if (eqByte(b, lo, case_sensitive)) matched = true;
                }
            }
            const ok = if (cl.negated) !matched else matched;
            break :blk if (ok) pos + 1 else null;
        },
    };
}

pub fn matchRegexAt(text: []const u8, pos: usize, pat: []const u8, case_sensitive: bool) ?usize {
    var p = pat;
    if (p.len > 0 and p[0] == '^') {
        if (pos != 0) return null;
        p = p[1..];
    }
    return matchHere(text, pos, p, case_sensitive);
}

fn matchHere(text: []const u8, pos: usize, pat: []const u8, case_sensitive: bool) ?usize {
    if (pat.len == 0) return pos;
    if (pat.len == 1 and pat[0] == '$') {
        return if (pos == text.len) pos else null;
    }
    var atom: Atom = .{ .byte = pat[0] };
    var rest_idx: usize = 1;
    if (pat[0] == '\\' and pat.len >= 2) {
        const esc = pat[1];
        atom = switch (esc) {
            'd', 'D', 'w', 'W', 's', 'S' => .{ .shorthand = esc },
            else => .{ .byte = esc },
        };
        rest_idx = 2;
    } else if (pat[0] == '.') {
        atom = .any;
    } else if (pat[0] == '[') {
        var j: usize = 1;
        var negated = false;
        if (j < pat.len and pat[j] == '^') {
            negated = true;
            j += 1;
        }
        const body_start = j;
        while (j < pat.len) : (j += 1) {
            if (pat[j] == '\\' and j + 1 < pat.len) {
                j += 1;
                continue;
            }
            if (pat[j] == ']' and j > body_start) break;
        }
        if (j < pat.len and pat[j] == ']') {
            atom = .{ .class = .{ .body = pat[body_start..j], .negated = negated } };
            rest_idx = j + 1;
        }
    }

    if (rest_idx < pat.len) {
        const q = pat[rest_idx];
        if (q == '*' or q == '+' or q == '?') {
            const after = pat[rest_idx + 1 ..];
            if (q == '?') {
                if (matchAtom(text, pos, atom, case_sensitive)) |next_pos| {
                    if (matchHere(text, next_pos, after, case_sensitive)) |end| return end;
                }
                return matchHere(text, pos, after, case_sensitive);
            }
            var cur = pos;
            var ends: [256]usize = undefined;
            var count: usize = 0;
            if (q == '*') {
                ends[count] = cur;
                count += 1;
            }
            while (count < ends.len) {
                const next_pos = matchAtom(text, cur, atom, case_sensitive) orelse break;
                cur = next_pos;
                ends[count] = cur;
                count += 1;
            }
            // Greedy: try longest match first.
            while (count > 0) {
                count -= 1;
                if (matchHere(text, ends[count], after, case_sensitive)) |end| return end;
            }
            return null;
        }
    }

    const next_pos = matchAtom(text, pos, atom, case_sensitive) orelse return null;
    return matchHere(text, next_pos, pat[rest_idx..], case_sensitive);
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
    try std.testing.expectEqual(@as(?usize, 8), matchRegexAt("JIRA-123 ok", 0, "[A-Z]+-[0-9]+", true));
    try std.testing.expectEqual(@as(?usize, 5), matchRegexAt("hello world", 0, "[^ \t]+", true));
    try std.testing.expectEqual(@as(?usize, 3), matchRegexAt("429 done", 0, "\\d+", true));
    try std.testing.expectEqual(@as(?usize, 7), matchRegexAt("foo_bar!", 0, "\\w+", true));
    try std.testing.expectEqual(@as(?usize, null), matchRegexAt("abc", 0, "\\d+", true));
}
