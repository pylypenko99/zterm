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

test "width lookup table matches reference for all Unicode scalar values" {
    const width = @import("width.zig");
    var cp: u32 = 0;
    while (cp <= 0x10ffff) : (cp += 1) {
        try expectEqual(width.ofRef(@intCast(cp)), width.of(@intCast(cp)));
    }
    // Spot-check overlapping zero-over-wide ranges and Cyrillic/CJK/emoji.
    try expectEqual(@as(u2, 0), width.of(0x302a));
    try expectEqual(@as(u2, 0), width.of(0x3099));
    try expectEqual(@as(u2, 1), width.of('Ж'));
    try expectEqual(@as(u2, 2), width.of('世'));
    try expectEqual(@as(u2, 2), width.of('😀'));
}

test "printRun batches Cyrillic, CJK, combining marks, and edge modes" {
    var f = try Fixture.init(5, 3, 10);
    defer f.deinit();
    // Mixed Cyrillic + ASCII wraps cleanly.
    f.feed("Привіт світ");
    try f.expectRow(0, "Приві");
    try f.expectRow(1, "т сві");
    try f.expectRow(2, "т");

    // CJK wrapping at odd column leaves filler on previous row.
    f = .{ .t = blk: {
        f.deinit();
        break :blk try Terminal.init(std.testing.allocator, 5, 3, 10);
    }, .p = .{ .gpa = std.testing.allocator } };
    f.feed("abcd世e\u{301}f");
    try f.expectRow(0, "abcd");
    try f.expectRow(1, "世ef");
    try expectEqual(true, f.t.main.row(0).cells[4].flags.filler);
    try expectEqual(0x301, f.t.extras.get(f.t.main.row(1).cells[2].extra).combining[0]);

    // Combining mark right after the last column (pending wrap).
    f.feed("\x1b[2;1Hабвгд\u{301}е");
    try expectEqual(0x301, f.t.extras.get(f.t.main.row(1).cells[4].extra).combining[0]);
    try f.expectRow(2, "е");

    // Combining mark on a wide character inside a batch.
    f.feed("\x1b[3;1H世\u{301}я");
    try expectEqual(0x301, f.t.extras.get(f.t.main.row(2).cells[0].extra).combining[0]);
    try expectEqual(@as(u32, 'я'), f.t.main.row(2).cells[2].cp);

    // Invalid UTF-8 inside a Cyrillic run becomes replacement characters.
    f.feed("\x1b[1;1H\x1b[2J\x1b[HЇ\xffЄ\xc3(");
    try f.expectRow(0, "Ї\u{fffd}Є\u{fffd}(");

    // DECAWM off, insert mode, and DEC graphics charset.
    f.feed("\x1b[1;1H\x1b[2J\x1b[H\x1b[?7lабвгде");
    try f.expectRow(0, "абвге");
    f.feed("\x1b[?7h\x1b[1;2H\x1b[4hж\x1b[4l");
    try f.expectRow(0, "ажбвг");
}

test "compact history eviction across chunks, clearHistory, and scroll regions" {
    const gpa = std.testing.allocator;
    const selection = @import("selection.zig");
    var t = try Terminal.init(gpa, 12, 6, 200);
    defer t.deinit();
    var p: parser.Parser = .{ .gpa = gpa };
    defer p.deinit();

    // Push 10,000 lines with max_history = 200 to span many FIFO chunks.
    var b: [32]u8 = undefined;
    for (0..10_000) |i| {
        const s = try std.fmt.bufPrint(&b, "\r\nL{d}", .{i});
        p.feed(&t, s);
    }
    try expectEqual(@as(usize, 200), t.main.history());
    try expectEqual(@as(usize, 206), t.main.len);
    const first_id = t.main.evicted;
    var s = selection.Selection.init(&t.main, .word, .{ .row = first_id, .x = 0 }, selection.default_separators);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try s.text(gpa, &t.main, &t.extras, &out);
    try expectStr("L9794", out.items);

    // clearHistory frees chunks and keeps subsequent scrolling working.
    t.main.clearHistory();
    try expectEqual(@as(usize, 0), t.main.history());
    p.feed(&t, "\r\nafter1\r\nafter2");
    try expectEqual(@as(usize, 2), t.main.history());

    // Large scrollUp/scrollDown/deleteLines with history == 0 and history > 0.
    for ([_]usize{ 0, 20 }) |hist| {
        var f = try Fixture.init(6, 8, hist);
        defer f.deinit();
        f.feed("0\r\n1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7");
        f.feed("\x1b[2;7r\x1b[7;1H\x1b[2S");
        try f.expectRow(0, "0");
        try f.expectRow(1, "3");
        try f.expectRow(4, "6");
        try f.expectRow(5, "");
        try f.expectRow(6, "");
        try f.expectRow(7, "7");
        f.feed("\x1b[2T");
        try f.expectRow(0, "0");
        try f.expectRow(1, "");
        try f.expectRow(2, "");
        try f.expectRow(3, "3");
        try f.expectRow(6, "6");
        try f.expectRow(7, "7");
        f.feed("\x1b[2;1H\x1b[3M");
        try f.expectRow(0, "0");
        try f.expectRow(1, "4");
        try f.expectRow(3, "6");
        try f.expectRow(4, "");
        try f.expectRow(7, "7");
    }
}

test "grapheme ZWJ emoji and skin tone modifiers attach to previous cell" {
    var f = try Fixture.init(10, 2, 0);
    defer f.deinit();
    // Family emoji sequence joined by ZWJ (U+200D)
    f.feed("👨\u{200d}👩\u{200d}👧x");
    const c0 = f.t.main.row(0).cells[0];
    try expectEqual(@as(u32, 0x1f468), c0.cp);
    const ex = f.t.extras.get(c0.extra);
    try expectEqual(@as(u32, 0x200d), ex.combining[0]);
    try expectEqual(@as(u32, 0x1f469), ex.combining[1]);
    try expectEqual(@as(u32, 0x200d), ex.combining[2]);
    try expectEqual(@as(u32, 0x1f467), ex.combining[3]);
    try expectEqual(@as(u32, 'x'), f.t.main.row(0).cells[2].cp);

    // Skin-tone modifier attaches to emoji
    f.feed("\x1b[2;1H👍🏽y");
    const c1 = f.t.main.row(1).cells[0];
    try expectEqual(@as(u32, 0x1f44d), c1.cp);
    try expectEqual(@as(u32, 0x1f3fd), f.t.extras.get(c1.extra).combining[0]);
    try expectEqual(@as(u32, 'y'), f.t.main.row(1).cells[2].cp);
}

test "OSC 9/9;4/99/777, OSC 133;D + output range, CSI ?2031/?996n, 14t/16t, DA1, Kitty & Sixel" {
    var f = try Fixture.init(40, 10, 20);
    defer f.deinit();

    // OSC 9;4 progress bar
    f.feed("\x1b]9;4;1;65\x07");
    try expectEqual(true, f.t.events.progress);
    try expectEqual(@as(u8, 65), f.t.progress.value);
    try expectEqual(.normal, f.t.progress.state);

    // OSC 9 notification
    f.feed("\x1b]9;Build done\x07");
    try expectEqual(true, f.t.events.notification);
    try expectStr("Build done", f.t.notification.body.items);

    // OSC 99 multi-part Kitty notification with base64 body
    f.t.events.notification = false;
    f.feed("\x1b]99;i=1:d=0:p=title;Cargo\x1b\\\x1b]99;i=1:d=1:p=body:u=2:e=1;b2s=\x1b\\");
    try expectEqual(true, f.t.events.notification);
    try expectStr("Cargo", f.t.notification.title.items);
    try expectStr("ok", f.t.notification.body.items);
    try expectEqual(@as(u8, 2), f.t.notification.urgency);

    // OSC 777 notification
    f.t.events.notification = false;
    f.feed("\x1b]777;notify;Title;Hello\x07");
    try expectEqual(true, f.t.events.notification);
    try expectStr("Title", f.t.notification.title.items);
    try expectStr("Hello", f.t.notification.body.items);

    // OSC 133 A/B/C/D and lastCommandOutputRange
    f.feed("\x1b]133;A\x07$ ls\r\n\x1b]133;C\x07alpha\r\nbeta\r\n\x1b]133;D;0\x07\x1b]133;A\x07$ ");
    try expectEqual(true, f.t.events.cmd_started);
    try expectEqual(true, f.t.events.cmd_finished);
    try expectEqual(@as(?i32, 0), f.t.last_exit_code);
    const rng = f.t.main.lastCommandOutputRange().?;
    var extracted: std.ArrayList(u8) = .empty;
    defer extracted.deinit(std.testing.allocator);
    try f.t.main.extractRangeText(&f.t.extras, rng[0], rng[1], std.testing.allocator, &extracted);
    try expectStr("alpha\nbeta", extracted.items);

    // CSI ?2031 + ?996n color scheme reporting
    f.feed("\x1b[?2031h\x1b[?996n");
    try expectStr("\x1b[?997;1n", f.t.reply.items);
    f.t.reply.clearRetainingCapacity();
    f.t.setColorScheme(false);
    try expectStr("\x1b[?997;2n", f.t.reply.items);

    // CSI 14t / 16t / DA1 Sixel flag
    f.t.cell_w = 9;
    f.t.cell_h = 18;
    f.t.win_w = 720;
    f.t.win_h = 432;
    f.t.reply.clearRetainingCapacity();
    f.feed("\x1b[14t\x1b[16t\x1b[c");
    try expectStr("\x1b[4;432;720t\x1b[6;18;9t\x1b[?62;4;22c", f.t.reply.items);

    // Kitty APC and Sixel DCS via parser
    f.t.reply.clearRetainingCapacity();
    f.feed("\x1b_Ga=T,i=9,f=32,s=1,v=1;/////w==\x1b\\");
    try expectStr("\x1b_Gi=9;OK\x1b\\", f.t.reply.items);
    try expectEqual(@as(usize, 1), f.t.graphics.images.count());
    f.feed("\x1bPq#0;2;100;0;0#0!5~\x1b\\");
    try expectEqual(@as(usize, 2), f.t.graphics.images.count());

    // XTGETTCAP (DCS +q): known caps (TN, indn) and unknown cap
    f.t.reply.clearRetainingCapacity();
    f.feed("\x1bP+q544e;696e646e;71756572792d6f732d6e616d65\x1b\\");
    try expectStr("\x1bP1+r544e=7a7465726d\x1b\\\x1bP1+r696e646e=1b5b257031256453\x1b\\\x1bP0+r71756572792d6f732d6e616d65\x1b\\", f.t.reply.items);
}

test {
    _ = @import("toml.zig");
    _ = @import("graphics.zig");
    _ = @import("hints.zig");
    _ = @import("search.zig");
    _ = @import("selection.zig");
    _ = @import("url.zig");
}
