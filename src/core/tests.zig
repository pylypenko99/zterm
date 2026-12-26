const std = @import("std");
const Terminal = @import("terminal.zig").Terminal;
const parser = @import("parser.zig");
const palette = @import("palette.zig");
const expectEqual = std.testing.expectEqual;
const expectStr = std.testing.expectEqualStrings;

const Fixture = struct {
    t: Terminal,
    p: parser.Parser,

    fn init(cols: usize, lines: usize, history: usize) !Fixture {
        const gpa = std.testing.allocator;
        return .{ .t = try Terminal.init(gpa, cols, lines, history), .p = .{ .gpa = gpa } };
    }
    fn deinit(f: *Fixture) void {
        f.p.deinit();
        f.t.deinit();
    }
    fn feed(f: *Fixture, s: []const u8) void {
        f.p.feed(&f.t, s);
    }
    fn expectRow(f: *Fixture, y: usize, want: []const u8) !void {
        try f.expectCells(f.t.screen().row(y).cells, want);
    }
    fn expectHistory(f: *Fixture, i: usize, want: []const u8) !void {
        try f.expectCells(f.t.screen().abs(i).cells, want);
    }
    fn expectCells(_: *Fixture, cells: anytype, want: []const u8) !void {
        var buf: [1024]u8 = undefined;
        var n: usize = 0;
        for (cells) |c| {
            if (c.flags.tail) continue;
            const cp: u21 = if (c.cp == 0) ' ' else @intCast(c.cp);
            n += try std.unicode.utf8Encode(cp, buf[n..]);
        }
        try expectStr(want, std.mem.trimEnd(u8, buf[0..n], " "));
    }
    fn expectCursor(f: *Fixture, x: usize, y: usize) !void {
        try expectEqual(x, f.t.cur.pos.x);
        try expectEqual(y, f.t.cur.pos.y);
    }
};

test "asciiRun agrees with a scalar scan at every position" {
    var buf: [150]u8 = @splat('a');
    for ([_]u8{ 0x1b, 0x1f, 0x7f, 0x80, 0xff, '\n' }) |bad| {
        for (0..buf.len) |i| {
            buf[i] = bad;
            defer buf[i] = 'a';
            try expectEqual(i, parser.asciiRun(&buf));
        }
    }
    buf[3] = ' ';
    buf[4] = '~';
    try expectEqual(buf.len, parser.asciiRun(&buf));
}

test "text, wrapping and scrollback" {
    var f = try Fixture.init(5, 2, 10);
    defer f.deinit();
    f.feed("abcde");
    try f.expectCursor(4, 0);
    f.feed("fg\r\nxyz");
    try f.expectRow(0, "fg");
    try f.expectRow(1, "xyz");
    try expectEqual(1, f.t.main.history());
    try f.expectHistory(0, "abcde");
    try expectEqual(true, f.t.main.abs(0).wrapped);
}

test "history is bounded and evicts the oldest line" {
    var f = try Fixture.init(8, 2, 3);
    defer f.deinit();
    for (0..20) |i| {
        var b: [16]u8 = undefined;
        f.feed(try std.fmt.bufPrint(&b, "\r\nl{d}", .{i}));
    }
    try expectEqual(3, f.t.main.history());
    try f.expectHistory(0, "l15");
    try f.expectRow(1, "l19");
}

test "sequences split across reads" {
    const s = "\x1b[1;31mж\x1b[0m\x1b]2;заголовок\x1b\\😀";
    var f = try Fixture.init(10, 2, 0);
    defer f.deinit();
    for (0..s.len) |i| f.feed(s[i..][0..1]);
    try f.expectRow(0, "ж😀");
    try expectStr("заголовок", f.t.title.items);
    const c = f.t.main.row(0).cells[0];
    try expectEqual(true, c.flags.bold);
    try expectEqual(1, c.fg.a);
    try expectEqual(true, f.t.main.row(0).cells[1].flags.wide);
    try f.expectCursor(3, 0);
}

test "invalid UTF-8 becomes replacement characters" {
    var f = try Fixture.init(10, 1, 0);
    defer f.deinit();
    f.feed("a\xffb\xc3(\xed\xa0\x80");
    try f.expectRow(0, "a\u{fffd}b\u{fffd}(\u{fffd}");
}

test "wide characters wrap whole and are cleared whole" {
    var f = try Fixture.init(5, 2, 0);
    defer f.deinit();
    f.feed("abcd世");
    try f.expectRow(0, "abcd");
    try f.expectRow(1, "世");
    f.feed("\x1b[2;2Hx");
    try f.expectRow(1, " x");
}

test "combining marks attach to the previous cell" {
    var f = try Fixture.init(5, 1, 0);
    defer f.deinit();
    f.feed("e\u{301}x");
    const c = f.t.main.row(0).cells[0];
    try expectEqual(0x301, f.t.extras.get(c.extra).combining[0]);
    try f.expectCursor(2, 0);
}

test "scroll region and line editing" {
    var f = try Fixture.init(4, 5, 10);
    defer f.deinit();
    f.feed("1\r\n2\r\n3\r\n4\r\n5\x1b[2;4r\x1b[4;1H\n");
    try f.expectRow(0, "1");
    try f.expectRow(1, "3");
    try f.expectRow(2, "4");
    try f.expectRow(3, "");
    try f.expectRow(4, "5");
    try expectEqual(0, f.t.main.history());
    f.feed("\x1b[2;1H\x1b[L");
    try f.expectRow(1, "");
    try f.expectRow(2, "3");
    f.feed("\x1b[r\x1b[1;1H\x1b[M");
    try f.expectRow(0, "");
    try f.expectRow(4, "");
    try expectEqual(0, f.t.main.history());
}

test "a region at the top feeds history and keeps the rows below" {
    var f = try Fixture.init(4, 3, 10);
    defer f.deinit();
    f.feed("a\r\nb\r\nst\x1b[1;2r\x1b[2;1H\nc");
    try f.expectRow(0, "b");
    try f.expectRow(1, "c");
    try f.expectRow(2, "st");
    try f.expectHistory(0, "a");
}

test "insert, delete and erase characters" {
    var f = try Fixture.init(8, 1, 0);
    defer f.deinit();
    f.feed("abcdef\x1b[1;2H\x1b[2@");
    try f.expectRow(0, "a  bcdef");
    f.feed("\x1b[2P");
    try f.expectRow(0, "abcdef");
    f.feed("\x1b[2X");
    try f.expectRow(0, "a  def");
    f.feed("\x1b[K");
    try f.expectRow(0, "a");
}

test "SGR colours in semicolon and colon forms" {
    var f = try Fixture.init(10, 1, 0);
    defer f.deinit();
    f.feed("\x1b[38;2;1;2;3;48;5;200;4:3ma\x1b[38:2::9:8:7;58:5:4mb\x1b[mc");
    const c = f.t.main.row(0).cells;
    try expectEqual(@as(@TypeOf(c[0].fg), .rgb(1, 2, 3)), c[0].fg);
    try expectEqual(@as(@TypeOf(c[0].fg), .indexed(200)), c[0].bg);
    try expectEqual(.curly, c[0].flags.underline);
    try expectEqual(@as(@TypeOf(c[0].fg), .rgb(9, 8, 7)), c[1].fg);
    try expectEqual(4, f.t.extras.get(c[1].extra).underline_color.a);
    try expectEqual(0, c[2].extra);
    try expectEqual(.default, c[2].fg.kind);
}

test "alternate screen restores contents and cursor" {
    var f = try Fixture.init(8, 3, 5);
    defer f.deinit();
    f.feed("main\x1b[?1049h\x1b[Halt\x1b[?1049l");
    try f.expectRow(0, "main");
    try f.expectCursor(4, 0);
    f.feed("\x1b[?1049h");
    try f.expectRow(0, "");
}

test "replies" {
    var f = try Fixture.init(8, 3, 0);
    defer f.deinit();
    f.feed("ab\x1b[6n\x1b[?2026$p\x1b[>5u\x1b[?u\x1b[<u\x1b[?u");
    try expectStr("\x1b[1;3R\x1b[?2026;2$y\x1b[?5u\x1b[?0u", f.t.reply.items);
}

test "OSC: hyperlinks, clipboard, colours" {
    var f = try Fixture.init(8, 1, 0);
    defer f.deinit();
    f.feed("\x1b]8;;https://a.b\x07x\x1b[1my\x1b[0mz\x1b]8;;\x07w");
    const c = f.t.main.row(0).cells;
    for (c[0..3]) |x| try expectStr("https://a.b", f.t.linkUri(f.t.extras.get(x.extra).link).?);
    try expectEqual(0, c[3].extra);
    f.feed("\x1b]52;c;aGVsbG8=\x07\x1b]4;1;#ff8000\x07\x1b]11;?\x07");
    try expectStr("hello", f.t.clipboard.items);
    try expectEqual(palette.hex(0xff8000), f.t.colors.table[1]);
    try expectStr("\x1b]11;rgb:1818/1818/1818\x1b\\", f.t.reply.items);
}

test "resize reflows long lines and back" {
    var f = try Fixture.init(10, 3, 20);
    defer f.deinit();
    f.feed("0123456789abcde\r\n$ ");
    try f.t.resize(4, 3);
    try f.expectHistory(0, "0123");
    try f.expectHistory(3, "cde");
    try f.expectHistory(4, "$");
    try f.expectCursor(2, 2);
    try f.t.resize(10, 3);
    try f.expectHistory(0, "0123456789");
    try f.expectHistory(1, "abcde");
    try f.expectHistory(2, "$");
    try f.expectCursor(2, 2);
}

test "random input and resizes keep the state consistent" {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    var f = try Fixture.init(20, 6, 50);
    defer f.deinit();
    const alphabet = "\x1b\x1b\x1b[[[]?;:0123456789ABCDEFGHJKLMPSTXZ@hlmrsu\r\n\t\x08ab \xe4\xb8\x96\xcc\x81\x07\\";
    var buf: [64]u8 = undefined;
    for (0..60_000) |i| {
        for (&buf) |*b| b.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        f.feed(&buf);
        if (i % 50 == 0) try f.t.resize(r.intRangeAtMost(usize, 1, 40), r.intRangeAtMost(usize, 1, 12));
        const g = f.t.screen();
        try std.testing.expect(f.t.cur.pos.x < g.cols and f.t.cur.pos.y < g.lines);
        try std.testing.expect(f.t.top <= f.t.bot and f.t.bot < g.lines);
        for (0..g.lines) |y| {
            const cells = g.row(y).cells;
            try expectEqual(g.cols, cells.len);
            for (cells[g.row(y).used..]) |c| try std.testing.expect(c.isDefault());
            for (cells, 0..) |c, x| {
                if (c.flags.wide) try std.testing.expect(x + 1 < cells.len and cells[x + 1].flags.tail);
                if (c.flags.tail) try std.testing.expect(x > 0 and cells[x - 1].flags.wide);
            }
        }
        f.t.reply.clearRetainingCapacity();
    }
}

test "extras and links are reclaimed once nothing uses them" {
    var f = try Fixture.init(20, 3, 2);
    defer f.deinit();
    const t = &f.t;
    // Used by history, the saved cursor and the inactive screen for the whole test.
    f.feed("\x1b]8;;http://history\x07h\x1b]8;;\x07\r\n\r\n\r\n");
    f.feed("e\u{301}\x1b]8;;http://saved\x07\x1b7\x1b]8;;\x07\x1b[?1047h\r");
    try expectEqual(1, t.main.history());
    var buf: [64]u8 = undefined;
    for (0..150_000) |i| {
        f.feed(try std.fmt.bufPrint(&buf, "\r\x1b]8;;http://x/{d}\x07n\u{301}", .{i}));
        const c = t.screen().row(t.cur.pos.y).cells[0];
        const e = t.extras.get(c.extra);
        try expectEqual(0x301, e.combining[0]);
        try expectStr(buf[6..][0..std.mem.findScalar(u8, buf[6..], 7).?], t.linkUri(e.link).?);
    }
    try std.testing.expect(t.links.items.len <= 65535);
    try expectEqual(0x301, t.extras.get(t.main.row(2).cells[0].extra).combining[0]);
    try expectStr("http://history", t.linkUri(t.extras.get(t.main.abs(0).cells[0].extra).link).?);
    f.feed("\x1b[?1047l\x1b8s");
    try expectStr("http://saved", t.linkUri(t.extras.get(t.main.row(2).cells[1].extra).link).?);
}

test "extras in use survive a full table" {
    var f = try Fixture.init(100, 10, 1000);
    defer f.deinit();
    var buf: [64]u8 = undefined;
    // More distinct colours than the table can hold, all still visible or in history.
    for (0..80_000) |i| {
        f.feed(try std.fmt.bufPrint(&buf, "\x1b[58:2::{d}:{d}:{d}mx", .{ i >> 16, i >> 8 & 255, i & 255 }));
    }
    const g = &f.t.main;
    for (0..65_535) |i| {
        const u = f.t.extras.get(g.abs(i / 100).cells[i % 100].extra).underline_color;
        try expectEqual([3]u8{ @intCast(i >> 16), @intCast(i >> 8 & 255), @intCast(i & 255) }, [3]u8{ u.a, u.g, u.b });
    }
    try expectEqual(0, g.abs(700).cells[0].extra);
}

test "link memory is bounded" {
    var f = try Fixture.init(10, 2, 0);
    defer f.deinit();
    const pad: [8000]u8 = @splat('p');
    var buf: [8100]u8 = undefined;
    for (0..5000) |i| {
        const uri = try std.fmt.bufPrint(&buf, "\x1b]8;;{d}{s}\x07", .{ i, pad });
        f.feed(uri);
        try std.testing.expect(f.t.cur.pen.extra != 0);
        try std.testing.expect(f.t.link_bytes <= 16 << 20);
    }
}

test "reset frees extras and links" {
    var f = try Fixture.init(10, 2, 5);
    defer f.deinit();
    f.feed("\x1b]8;;http://a\x07xe\u{301}\x1b7\r\n\n\n\x1bc");
    try expectEqual(0, f.t.extras.list.items.len);
    try expectEqual(0, f.t.links.items.len);
    try expectEqual(0, f.t.link_bytes);
}

test {
    _ = @import("toml.zig");
    _ = @import("selection.zig");
}
