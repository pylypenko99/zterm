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
                if (c.flags.wide or c.flags.tail) try std.testing.expect(g.row(y).has_wide);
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

const Grid = @import("grid.zig").Grid;
const Cell = @import("cell.zig").Cell;

fn checkGridInvariants(g: *const Grid) !void {
    try expectEqual(g.hist_len + g.lines, g.len);
    for (0..g.len) |i| {
        const row = g.abs(i);
        const is_active = i >= g.hist_len;
        if (is_active) {
            try expectEqual(g.cols, row.cells.len);
            for (row.cells[row.used..]) |c| try std.testing.expect(c.isDefault());
        }
        var found_wide = false;
        for (row.cells, 0..) |c, x| {
            if (c.flags.wide) {
                found_wide = true;
                try std.testing.expect(x + 1 < row.cells.len and row.cells[x + 1].flags.tail);
            }
            if (c.flags.tail) {
                found_wide = true;
                try std.testing.expect(x > 0 and row.cells[x - 1].flags.wide);
            }
        }
        if (found_wide) try std.testing.expect(row.has_wide);
    }
}

fn expectCellsEqual(a: *const Terminal, b: *const Terminal, ca: Cell, cb: Cell) !void {
    try expectEqual(ca.cp, cb.cp);
    try expectEqual(ca.fg, cb.fg);
    try expectEqual(ca.bg, cb.bg);
    try expectEqual(ca.flags, cb.flags);
    const ea = a.extras.get(ca.extra);
    const eb = b.extras.get(cb.extra);
    try expectEqual(ea.combining, eb.combining);
    try expectEqual(ea.underline_color, eb.underline_color);
    const la = a.linkUri(ea.link);
    const lb = b.linkUri(eb.link);
    if (la == null and lb == null) return;
    try std.testing.expect(la != null and lb != null);
    try expectStr(la.?, lb.?);
}

fn expectGridsEqual(a: *const Terminal, b: *const Terminal, ga: *const Grid, gb: *const Grid) !void {
    try checkGridInvariants(ga);
    try checkGridInvariants(gb);
    try expectEqual(ga.cols, gb.cols);
    try expectEqual(ga.lines, gb.lines);
    try expectEqual(ga.hist_len, gb.hist_len);
    try expectEqual(ga.len, gb.len);
    for (0..ga.len) |i| {
        const ra = ga.abs(i);
        const rb = gb.abs(i);
        try expectEqual(ra.wrapped, rb.wrapped);
        try expectEqual(ra.mark, rb.mark);
        for (0..ga.cols) |x| {
            try expectCellsEqual(a, b, ra.cellAt(x), rb.cellAt(x));
        }
    }
}

fn expectTerminalsEqual(a: *Terminal, b: *Terminal) !void {
    try expectEqual(a.cur.pos, b.cur.pos);
    try expectEqual(a.cur.pending, b.cur.pending);
    try expectCellsEqual(a, b, a.cur.pen, b.cur.pen);
    try expectEqual(a.alt_active, b.alt_active);
    try expectEqual(a.top, b.top);
    try expectEqual(a.bot, b.bot);
    try expectEqual(a.modes, b.modes);
    try expectEqual(a.keyboardFlags(), b.keyboardFlags());
    try expectStr(a.title.items, b.title.items);
    try expectStr(a.cwd.items, b.cwd.items);
    try expectStr(a.clipboard.items, b.clipboard.items);
    try expectStr(a.reply.items, b.reply.items);
    try expectStr(a.notification.title.items, b.notification.title.items);
    try expectStr(a.notification.body.items, b.notification.body.items);
    try expectEqual(a.notification.urgency, b.notification.urgency);
    try expectEqual(a.colors, b.colors);
    try expectGridsEqual(a, b, &a.main, &b.main);
    try expectGridsEqual(a, b, &a.alt, &b.alt);
}

test "every sequence split at every byte position matches whole feed" {
    const seqs = [_][]const u8{
        // CSI SGR (standard, truecolor, empty params, colon subparams, 33-param overflow)
        "\x1b[38;5;196mR\x1b[0m",
        "\x1b[38;2;12;34;56;48;2;99;88;77;1;3;4mX\x1b[m",
        "\x1b[1;mA",
        "\x1b[;31mA",
        "\x1b[38:2::10:20:30;4:3;58:5:9mU\x1b[0m",
        "\x1b[1;2;3;4;5;6;7;8;9;10;11;12;13;14;15;16;17;18;19;20;21;22;23;24;25;26;27;28;29;30;31;32;33;31mA",
        // CSI cursor movement, scrolling & editing
        "abcdef\r\n123456\x1b[2;4HX",
        "\x1b[;5HX",
        "\x1b[2;H",
        "abcdef\x1b[1;2H\x1b[2@\x1b[1P\x1b[2X\x1b[K",
        "\x1b[2;4r\x1b[4;1H\n\x1b[L\x1b[M\x1b[r",
        // CSI private modes, prefixes, intermediates & queries
        "\x1b[?25l\x1b[?25h\x1b[?1049hHi\x1b[?1049l",
        "\x1b[>5u\x1b[?u\x1b[<u",
        "\x1b[5 q\x1b[0 q",
        "\x1b[6n\x1b[?2026$p\x1b[c\x1b[>c",
        // Embedded C0 inside CSI
        "\x1b[1;\x0831mA",
        // ESC & CRLF
        "abc\r\ndef\x1b7\x1b[2;2HX\x1b8Y\x1b(0q\x1b(Ba",
        // OSC & DCS
        "\x1b]2;Заголовок\x1b\\A",
        "\x1b]8;;https://example.com\x07link\x1b]8;;\x07",
        "\x1b]4;1;#ff8000\x07\x1b]11;?\x07",
        "\x1bP+q544e;524742\x1b\\",
        // UTF-8, Cyrillic, CJK, wide chars, combining marks, skin-tone, ZWJ, invalid UTF-8
        "Привіт 世😀e\u{0301}a\xff\xc3(\xed\xa0\x80z",
        "世b\x1b[1;1HЖ",
        "a🏽",
        "👋🏽",
        "abcd世\x1b[1;1H\x1b[1;5H世",
    };

    for (seqs) |seq| {
        var whole = try Fixture.init(12, 6, 20);
        defer whole.deinit();
        whole.feed(seq);
        try checkGridInvariants(&whole.t.main);
        try checkGridInvariants(&whole.t.alt);

        // All 2-way splits
        for (1..seq.len) |k| {
            var split = try Fixture.init(12, 6, 20);
            defer split.deinit();
            split.feed(seq[0..k]);
            split.feed(seq[k..]);
            try expectTerminalsEqual(&whole.t, &split.t);
        }

        // Byte-by-byte feed
        var one = try Fixture.init(12, 6, 20);
        defer one.deinit();
        for (0..seq.len) |i| one.feed(seq[i..][0..1]);
        try expectTerminalsEqual(&whole.t, &one.t);
    }

    // All 3-way splits on critical multi-param CSI sequences
    const three_way = [_][]const u8{
        "\x1b[38;5;196mR",
        "\x1b[12;34H",
        "\x1b[38:2::1:2:3mA",
    };
    for (three_way) |seq| {
        var whole = try Fixture.init(12, 6, 20);
        defer whole.deinit();
        whole.feed(seq);
        for (1..seq.len) |k1| {
            for (k1 + 1..seq.len) |k2| {
                var split = try Fixture.init(12, 6, 20);
                defer split.deinit();
                split.feed(seq[0..k1]);
                split.feed(seq[k1..k2]);
                split.feed(seq[k2..]);
                try expectTerminalsEqual(&whole.t, &split.t);
            }
        }
    }
}

test "wide characters keep has_wide and split cleanly after resize" {
    // Main screen (reflow)
    var f = try Fixture.init(10, 4, 20);
    defer f.deinit();
    f.feed("世😀ab");
    try f.t.resize(5, 4);
    try checkGridInvariants(&f.t.main);
    try std.testing.expect(f.t.main.row(0).has_wide);

    // Overwrite left half of first wide char at (1,1)
    f.feed("\x1b[1;1Hx");
    try checkGridInvariants(&f.t.main);
    try f.expectRow(0, "x 😀a");

    // Overwrite right half (tail) of second wide char at (1,4)
    f.feed("\x1b[1;4Hy");
    try checkGridInvariants(&f.t.main);
    try f.expectRow(0, "x  ya");

    // Reflow narrower and overwrite wide char with Cyrillic printRun
    var f2 = try Fixture.init(5, 4, 20);
    defer f2.deinit();
    f2.feed("世😀ab");
    try f2.t.resize(3, 4);
    try checkGridInvariants(&f2.t.main);
    try std.testing.expect(f2.t.main.row(0).has_wide);
    f2.feed("\x1b[1;1HЖ");
    try checkGridInvariants(&f2.t.main);
    try f2.expectRow(0, "Ж");

    // eraseCells, insertBlanks, deleteCells after resize
    var f3 = try Fixture.init(10, 4, 20);
    defer f3.deinit();
    f3.feed("世😀");
    try f3.t.resize(6, 4);
    try checkGridInvariants(&f3.t.main);
    f3.feed("\x1b[1;2H\x1b[1X");
    try checkGridInvariants(&f3.t.main);
    f3.feed("\x1b[1;1H世😀\x1b[1;2H\x1b[1@");
    try checkGridInvariants(&f3.t.main);
    f3.feed("\x1b[1;1H世😀\x1b[1;2H\x1b[1P");
    try checkGridInvariants(&f3.t.main);

    // Alt screen (non-reflow)
    var a = try Fixture.init(10, 4, 0);
    defer a.deinit();
    a.feed("\x1b[?1049h世😀ab");
    try a.t.resize(5, 4);
    try checkGridInvariants(&a.t.alt);
    try std.testing.expect(a.t.alt.row(0).has_wide);
    a.feed("\x1b[1;1Hx");
    try checkGridInvariants(&a.t.alt);
    try a.expectRow(0, "x 😀a");
    a.feed("\x1b[1;4Hy");
    try checkGridInvariants(&a.t.alt);
    try a.expectRow(0, "x  ya");
}

test "fuzz parser and terminal with arbitrary bytes, random chunk splits, and resizes" {
    var prng = std.Random.DefaultPrng.init(0xf022_9a5e);
    const rng = prng.random();
    var f = try Fixture.init(16, 6, 32);
    defer f.deinit();

    const specials = [_][]const u8{
        "\x1b[", "\x1b]", "\x1bP", "\x1b_", "\x1b\\", "\x07", "\x1b[?", "\x1b[>", "\x1b[38;2;",
        "\x1b[38:2::", "\x1b[1049h", "\x1b[1049l", "\x1b_Ga=T,f=32,s=1,v=1;", "\x1bPq#0;2;100;0;0",
        "世", "😀", "\u{200d}", "\u{0301}", "\r\n", "\x18", "\x1a",
    };

    var stream: [512]u8 = undefined;
    for (0..400) |iter| {
        var n: usize = 0;
        while (n < stream.len) {
            if (rng.uintLessThan(u8, 4) == 0) {
                const tok = specials[rng.uintLessThan(usize, specials.len)];
                const copy = @min(tok.len, stream.len - n);
                @memcpy(stream[n..][0..copy], tok[0..copy]);
                n += copy;
            } else {
                stream[n] = rng.int(u8);
                n += 1;
            }
        }
        // Feed in random chunk sizes (1..23 bytes) to stress every split boundary
        var pos: usize = 0;
        while (pos < n) {
            const chunk = rng.intRangeAtMost(usize, 1, 23);
            const end = @min(pos + chunk, n);
            f.feed(stream[pos..end]);
            pos = end;
        }
        if (iter % 15 == 0) {
            try f.t.resize(rng.intRangeAtMost(usize, 2, 32), rng.intRangeAtMost(usize, 1, 10));
        }
        try checkGridInvariants(&f.t.main);
        try checkGridInvariants(&f.t.alt);
        try std.testing.expect(f.t.cur.pos.x < f.t.screen().cols and f.t.cur.pos.y < f.t.screen().lines);
        try std.testing.expect(f.t.top <= f.t.bot and f.t.bot < f.t.screen().lines);
        try std.testing.expect(f.t.graphics.total_bytes <= f.t.graphics.max_bytes);
        f.t.reply.clearRetainingCapacity();
    }
}

test "parser collapses repeated CR before LF identically to CRLF" {
    var a = try Fixture.init(16, 6, 20);
    defer a.deinit();
    a.feed("y\r\nhello\r\nworld\nend");

    var b = try Fixture.init(16, 6, 20);
    defer b.deinit();
    b.feed("y\r\r\nhello\r\r\r\nworld\nend");
    try expectTerminalsEqual(&a.t, &b.t);

    var c = try Fixture.init(16, 6, 20);
    defer c.deinit();
    c.feed("ab\r\r\rcd\r\n");
    try c.expectRow(0, "cd");
    try std.testing.expectEqual(@as(usize, 0), c.t.cur.pos.x);
    try std.testing.expectEqual(@as(usize, 1), c.t.cur.pos.y);
}

test "OSC 8 hyperlink table reclaims evicted links and bounds memory" {
    var f = try Fixture.init(80, 10, 50);
    defer f.deinit();
    var buf: [160]u8 = undefined;
    for (0..4000) |i| {
        const s = try std.fmt.bufPrint(&buf, "\x1b]8;;https://example.com/log/{d}\x1b\\link{d}\x1b]8;;\x1b\\\r\n", .{ i, i });
        f.feed(s);
        if (i == 2048) {
            try std.testing.expect(f.t.link_ids.count() < 128);
        }
    }
    const last_row = f.t.main.row(8);
    const lid = f.t.extras.get(last_row.cells[0].extra).link;
    try std.testing.expect(lid != 0);
    try std.testing.expectEqualStrings("https://example.com/log/3999", f.t.linkUri(lid).?);
    try std.testing.expect(f.t.links.items.len <= 2048);
    try std.testing.expectEqual(f.t.links.items.len, f.t.link_ids.count() + f.t.free_link_ids.items.len);
}

test "terminal.osc52 policy enforces copy and paste restrictions" {
    var f = try Fixture.init(16, 4, 0);
    defer f.deinit();

    // disabled: ignores both copy and paste query
    f.t.features.osc52 = .disabled;
    f.feed("\x1b]52;c;aGVsbG8=\x07\x1b]52;c;?\x07");
    try std.testing.expect(!f.t.events.clipboard_set);
    try std.testing.expect(!f.t.events.clipboard_get);
    try std.testing.expectEqual(@as(usize, 0), f.t.clipboard.items.len);

    // only_copy: allows copy, blocks paste query
    f.t.features.osc52 = .only_copy;
    f.feed("\x1b]52;c;aGVsbG8=\x07\x1b]52;c;?\x07");
    try std.testing.expect(f.t.events.clipboard_set);
    try std.testing.expect(!f.t.events.clipboard_get);
    try expectStr("hello", f.t.clipboard.items);

    // only_paste: allows paste query, ignores copy
    f.t.events = .{};
    f.t.features.osc52 = .only_paste;
    f.feed("\x1b]52;c;d29ybGQ=\x07\x1b]52;c;?\x07");
    try std.testing.expect(!f.t.events.clipboard_set);
    try std.testing.expect(f.t.events.clipboard_get);
    try expectStr("hello", f.t.clipboard.items);

    // copy_paste: allows both
    f.t.events = .{};
    f.t.features.osc52 = .copy_paste;
    f.feed("\x1b]52;c;d29ybGQ=\x07\x1b]52;c;?\x07");
    try std.testing.expect(f.t.events.clipboard_set);
    try std.testing.expect(f.t.events.clipboard_get);
    try expectStr("world", f.t.clipboard.items);
}

test "CSI ?2027 grapheme clustering and CSI ?2048 in-band resize" {
    var f = try Fixture.init(20, 5, 0);
    defer f.deinit();
    f.t.cell_w = 10;
    f.t.cell_h = 20;
    f.t.win_w = 200;
    f.t.win_h = 100;

    // DECRQM before enabling
    f.feed("\x1b[?2027$p\x1b[?2048$p");
    try expectStr("\x1b[?2027;2$y\x1b[?2048;2$y", f.t.reply.items);
    f.t.reply.clearRetainingCapacity();

    // Enable ?2027 and ?2048 (?2048h reports immediately)
    f.feed("\x1b[?2027h\x1b[?2048h\x1b[?2027$p\x1b[?2048$p");
    try expectStr("\x1b[48;5;20;100;200t\x1b[?2027;1$y\x1b[?2048;1$y", f.t.reply.items);
    f.t.reply.clearRetainingCapacity();

    // Resize triggers ?2048 notification
    f.t.win_w = 300;
    f.t.win_h = 160;
    try f.t.resize(30, 8);
    try expectStr("\x1b[48;8;30;160;300t", f.t.reply.items);
    f.t.reply.clearRetainingCapacity();

    // Disable ?2048 stops reports
    f.feed("\x1b[?2048l");
    try f.t.resize(20, 5);
    try std.testing.expectEqual(@as(usize, 0), f.t.reply.items.len);

    // Flag pair (UA = U+1F1FA U+1F1E6) clusters into a single wide cell
    f.feed("\x1b[H\x1b[2J\xf0\x9f\x87\xba\xf0\x9f\x87\xa6");
    const r0 = f.t.main.row(0);
    try std.testing.expectEqual(@as(u21, 0x1F1FA), r0.cells[0].cp);
    try std.testing.expect(r0.cells[0].flags.wide);
    try std.testing.expect(r0.cells[1].flags.tail);
    try std.testing.expectEqual(@as(u21, 0x1F1E6), f.t.extras.get(r0.cells[0].extra).combining[0]);
    try std.testing.expectEqual(@as(usize, 2), f.t.cur.pos.x);

    // Heart + VS16 (U+2764 U+FE0F) widens to 2 columns
    f.feed("\x1b[2;1H\xe2\x9d\xa4\xef\xb8\x8f");
    const r1 = f.t.main.row(1);
    try std.testing.expectEqual(@as(u21, 0x2764), r1.cells[0].cp);
    try std.testing.expect(r1.cells[0].flags.wide);
    try std.testing.expect(r1.cells[1].flags.tail);
    try std.testing.expectEqual(@as(u21, 0xFE0F), f.t.extras.get(r1.cells[0].extra).combining[0]);
    try std.testing.expectEqual(@as(usize, 2), f.t.cur.pos.x);

    // Hangul Jamo L + V + T (U+1100 U+1161 U+11A8) clusters into one cell
    f.feed("\x1b[3;1H\xe1\x84\x80\xe1\x85\xa1\xe1\x86\xa8");
    const r2 = f.t.main.row(2);
    try std.testing.expectEqual(@as(u21, 0x1100), r2.cells[0].cp);
    const ex = f.t.extras.get(r2.cells[0].extra);
    try std.testing.expectEqual(@as(u21, 0x1161), ex.combining[0]);
    try std.testing.expectEqual(@as(u21, 0x11A8), ex.combining[1]);
}

test {
    _ = @import("toml.zig");
    _ = @import("graphics.zig");
    _ = @import("hints.zig");
    _ = @import("regex.zig");
    _ = @import("search.zig");
    _ = @import("selection.zig");
    _ = @import("url.zig");
    _ = @import("fuzz_tests.zig");
    _ = @import("vt_compliance_tests.zig");
}
