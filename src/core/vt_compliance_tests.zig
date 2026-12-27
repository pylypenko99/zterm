//! esctest-style VT220/xterm compliance tests + PNG filter/color-type matrix.
const std = @import("std");
const Terminal = @import("terminal.zig").Terminal;
const parser = @import("parser.zig");
const cell = @import("cell.zig");
const graphics = @import("graphics.zig");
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
    fn takeReply(f: *Fixture, buf: []u8) []const u8 {
        const n = @min(buf.len, f.t.reply.items.len);
        @memcpy(buf[0..n], f.t.reply.items[0..n]);
        f.t.reply.clearRetainingCapacity();
        return buf[0..n];
    }
    fn expectRow(f: *Fixture, y: usize, want: []const u8) !void {
        var buf: [1024]u8 = undefined;
        var n: usize = 0;
        for (f.t.screen().row(y).cells) |c| {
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

test "compliance: DECAWM pending wrap state and clearing sequences" {
    var f = try Fixture.init(5, 3, 4);
    defer f.deinit();

    // Exact width sets pending wrap, keeps cursor at cols-1
    f.feed("12345");
    try f.expectCursor(4, 0);
    try expectEqual(true, f.t.cur.pending);
    f.feed("6");
    try f.expectCursor(1, 1);
    try expectEqual(false, f.t.cur.pending);
    try expectEqual(true, f.t.screen().row(0).wrapped);
    try f.expectRow(0, "12345");
    try f.expectRow(1, "6");

    // Each clearing sequence must clear pending wrap
    const clearers = [_][]const u8{
        "\x08",     // BS
        "\x1b[D",   // CUB
        "\x1b[C",   // CUF
        "\x1b[5G",  // CHA
        "\x1b[K",   // EL
        "\x1b[J",   // ED
        "\r",       // CR
        "\n",       // LF
        "\x1b[@",   // ICH
        "\x1b[P",   // DCH
        "\x1b[X",   // ECH
    };
    for (clearers) |seq| {
        f.feed("\x1b[1;1Habcde");
        try expectEqual(true, f.t.cur.pending);
        f.feed(seq);
        try expectEqual(false, f.t.cur.pending);
    }

    // DECAWM off overwrites last column instead of wrapping
    f.feed("\x1b[2J\x1b[1;1H\x1b[?7labcdefg");
    try f.expectRow(0, "abcdg");
    try f.expectRow(1, "");
    try f.expectCursor(4, 0);

    // Wide char at last column wraps cleanly with filler cell
    f.feed("\x1b[?7h\x1b[2J\x1b[1;5H中");
    try expectEqual(true, f.t.screen().row(0).cells[4].flags.filler);
    try expectEqual(true, f.t.screen().row(0).wrapped);
    try expectEqual(@as(u32, '中'), f.t.screen().row(1).cells[0].cp);
    try expectEqual(true, f.t.screen().row(1).cells[1].flags.tail);
    try f.expectCursor(2, 1);
}

test "compliance: DECSTBM, DECOM, CPR, DECXCPR, DECSC/DECRC, and resize clamping" {
    var f = try Fixture.init(10, 6, 4);
    defer f.deinit();
    var rbuf: [128]u8 = undefined;

    // Invalid margin (top >= bot) ignored
    f.feed("\x1b[4;2r");
    try expectEqual(@as(usize, 0), f.t.top);
    try expectEqual(@as(usize, 5), f.t.bot);

    // Valid margin homes cursor
    f.feed("\x1b[3;3H\x1b[2;4r");
    try expectEqual(@as(usize, 1), f.t.top);
    try expectEqual(@as(usize, 3), f.t.bot);
    try f.expectCursor(0, 0);

    // DECOM moves to (0, top), clamps CUP to bot, and affects both CSI 6n and CSI ?6n
    f.feed("\x1b[?6h");
    try f.expectCursor(0, 1);
    f.feed("\x1b[10;3H");
    try f.expectCursor(2, 3);
    f.feed("\x1b[6n");
    try expectStr("\x1b[3;3R", f.takeReply(&rbuf));
    f.feed("\x1b[?6n");
    try expectStr("\x1b[?3;3R", f.takeReply(&rbuf));

    // DECSC/DECRC saves and restores origin mode and position
    f.feed("\x1b7\x1b[?6l\x1b[1;1H");
    try expectEqual(false, f.t.modes.origin);
    try f.expectCursor(0, 0);
    f.feed("\x1b8");
    try expectEqual(true, f.t.modes.origin);
    try f.expectCursor(2, 3);

    // Resize smaller after DECSC clamps restored cursor within bounds
    f.feed("\x1b[?6l\x1b[6;10H\x1b7");
    try f.t.resize(4, 3);
    f.feed("\x1b8");
    try expectEqual(@as(usize, 3), f.t.cur.pos.x);
    try expectEqual(@as(usize, 2), f.t.cur.pos.y);

    // Margins reset with CSI 0;0r
    f.feed("\x1b[2;3r\x1b[0;0r");
    try expectEqual(@as(usize, 0), f.t.top);
    try expectEqual(@as(usize, 2), f.t.bot);

    // CUU/CUD stop at margins when inside, screen edges when outside; LF/RI outside margins don't scroll
    try f.t.resize(8, 6);
    f.feed("\x1b[2;4r\x1b[3;1H\x1b[10A");
    try f.expectCursor(0, 1);
    f.feed("\x1b[10B");
    try f.expectCursor(0, 3);
    f.feed("\x1b[1;1HTOP\x1b[1;1H\x1bM");
    try f.expectRow(0, "TOP");
    f.feed("\x1b[5;1HBOT\x1b[5;1H\n");
    try f.expectCursor(0, 5);
    try f.expectRow(4, "BOT");
    // VT220/xterm rule: CUU stops at top margin if y >= top (even below bot), else row 0.
    f.feed("\x1b[6;1H\x1b[10A");
    try f.expectCursor(0, 1);
    f.feed("\x1b[1;1H\x1b[10A");
    try f.expectCursor(0, 0);
    // CUD stops at bot margin if y <= bot (even above top), else last row.
    f.feed("\x1b[10B");
    try f.expectCursor(0, 3);
    f.feed("\x1b[5;1H\x1b[10B");
    try f.expectCursor(0, 5);
}

test "compliance: editing, tabs, DECSEL/DECSED, DECSTR, DECALN, RIS, and alt screen" {
    var f = try Fixture.init(10, 5, 4);
    defer f.deinit();

    // ICH / DCH / ECH
    f.feed("ABCDEF\x1b[1;3H\x1b[2@");
    try f.expectRow(0, "AB  CDEF");
    f.feed("\x1b[1;3H\x1b[2P");
    try f.expectRow(0, "ABCDEF");
    f.feed("\x1b[1;2H\x1b[2X");
    try f.expectRow(0, "A  DEF");

    // IL / DL inside scroll region vs outside
    f.feed("\x1b[2J\x1b[1;1Hr0\r\nr1\r\nr2\r\nr3\r\nr4\x1b[2;4r");
    f.feed("\x1b[2;1H\x1b[1L");
    try f.expectRow(0, "r0");
    try f.expectRow(1, "");
    try f.expectRow(2, "r1");
    try f.expectRow(3, "r2");
    try f.expectRow(4, "r4");
    f.feed("\x1b[2;1H\x1b[1M");
    try f.expectRow(1, "r1");
    try f.expectRow(2, "r2");
    try f.expectRow(3, "");
    try f.expectRow(4, "r4");
    // Outside region IL/DL is a no-op
    f.feed("\x1b[1;1H\x1b[1L");
    try f.expectRow(0, "r0");
    f.feed("\x1b[5;1H\x1b[1M");
    try f.expectRow(4, "r4");

    // SU / SD / REP / CNL / CPL / HPA / VPA
    f.feed("\x1b[r\x1b[2J\x1b[1;1HL0\r\nL1\r\nL2\x1b[1S");
    try f.expectRow(0, "L1");
    try f.expectRow(1, "L2");
    f.feed("\x1b[1T");
    try f.expectRow(1, "L1");
    try f.expectRow(2, "L2");
    f.feed("\x1b[1;1HX\x1b[3b");
    try f.expectRow(0, "XXXX");
    f.feed("\x1b[1;5H\x1b[2E");
    try f.expectCursor(0, 2);
    f.feed("\x1b[1F");
    try f.expectCursor(0, 1);
    f.feed("\x1b[7`\x1b[4d");
    try f.expectCursor(6, 3);

    // HTS / CHT / CBT / TBC
    f.feed("\x1b[3g\x1b[1;4H\x1bH\x1b[1;8H\x1bH\x1b[1;1H\x1b[1I");
    try f.expectCursor(3, 0);
    f.feed("\x1b[1I");
    try f.expectCursor(7, 0);
    f.feed("\x1b[1Z");
    try f.expectCursor(3, 0);
    f.feed("\x1b[0g\x1b[1;1H\x1b[1I");
    try f.expectCursor(7, 0);

    // DECSED (CSI ? J) works; DECSEL (CSI ? K) is currently ignored or selective
    f.feed("\x1b[2J\x1b[1;1H12345\r\n67890\x1b[2;3H\x1b[?0J");
    try f.expectRow(0, "12345");
    try f.expectRow(1, "67");

    // DECSTR resets modes, pen, charsets, margins, pending wrap, and saved cursor without clearing screen
    f.feed("\x1b[2J\x1b[1;1HKEEP\x1b[2;4r\x1b[?6h\x1b[1;31m\x1b[3;3H\x1b7\x1b[!p");
    try f.expectRow(0, "KEEP");
    try expectEqual(false, f.t.modes.origin);
    try expectEqual(@as(usize, 0), f.t.top);
    try expectEqual(@as(usize, 4), f.t.bot);
    try expectEqual(false, f.t.cur.pending);
    try expectEqual(false, f.t.cur.pen.flags.bold);
    f.feed("\x1b8");
    try f.expectCursor(0, 0);
    try expectEqual(false, f.t.modes.origin);

    // DECALN resets margins and DECOM, homes cursor, fills screen with 'E'
    f.feed("\x1b[2;4r\x1b[?6h\x1b#8");
    try expectEqual(@as(usize, 0), f.t.top);
    try expectEqual(@as(usize, 4), f.t.bot);
    try expectEqual(false, f.t.modes.origin);
    try f.expectCursor(0, 0);
    try f.expectRow(0, "EEEEEEEEEE");
    try f.expectRow(4, "EEEEEEEEEE");

    // Alt screen 47 preserves contents; 1049 clears alt & saves/restores main cursor
    f.feed("\x1b[2J\x1b[2;3HMAIN\x1b[?1049h\x1b[1;1HALT");
    try expectEqual(true, f.t.alt_active);
    try f.expectRow(0, "ALT");
    f.feed("\x1b[?1049l");
    try expectEqual(false, f.t.alt_active);
    try f.expectCursor(6, 1);
    f.feed("\x1b[?47h");
    try f.expectRow(0, "ALT");
    f.feed("\x1b[?47l");

    // RIS full reset
    f.feed("\x1bc");
    try f.expectRow(0, "");
    try f.expectCursor(0, 0);
}

test "compliance: SGR colon subparameters, underlines, and invalid values" {
    var f = try Fixture.init(16, 2, 0);
    defer f.deinit();

    // Colon RGB with empty colorspace id + following attribute
    f.feed("\x1b[38:2::10:20:30;1mA");
    const c0 = f.t.screen().row(0).cells[0];
    try expectEqual(cell.Color.rgb(10, 20, 30), c0.fg);
    try expectEqual(true, c0.flags.bold);

    // Colon RGB without colorspace id
    f.feed("\x1b[0;38:2:40:50:60mB");
    try expectEqual(cell.Color.rgb(40, 50, 60), f.t.screen().row(0).cells[1].fg);

    // Semicolon RGB + italic
    f.feed("\x1b[0;38;2;70;80;90;3mC");
    const c2 = f.t.screen().row(0).cells[2];
    try expectEqual(cell.Color.rgb(70, 80, 90), c2.fg);
    try expectEqual(true, c2.flags.italic);

    // Colon 256-color bg + colon underline color
    f.feed("\x1b[0;48:5:196;58:2::255:128:0;4:3mD");
    const c3 = f.t.screen().row(0).cells[3];
    try expectEqual(cell.Color.indexed(196), c3.bg);
    try expectEqual(cell.Underline.curly, c3.flags.underline);
    try expectEqual(cell.Color.rgb(255, 128, 0), f.t.extras.get(c3.extra).underline_color);

    // All underline styles 4:0..4:5
    const want_ul = [_]cell.Underline{ .none, .single, .double, .curly, .dotted, .dashed };
    for (want_ul, 0..) |ul, i| {
        var b: [16]u8 = undefined;
        f.feed(try std.fmt.bufPrint(&b, "\x1b[4:{d}mU", .{i}));
        try expectEqual(ul, f.t.screen().row(0).cells[4 + i].flags.underline);
    }

    // Resetters 21/22/23/24/27/29/53/55/59
    f.feed("\x1b[1;2;3;7;9;21;53mE");
    const ce = f.t.screen().row(0).cells[10];
    try expectEqual(true, ce.flags.bold);
    try expectEqual(true, ce.flags.dim);
    try expectEqual(true, ce.flags.italic);
    try expectEqual(true, ce.flags.inverse);
    try expectEqual(true, ce.flags.strike);
    try expectEqual(true, ce.flags.overline);
    try expectEqual(cell.Underline.double, ce.flags.underline);
    f.feed("\x1b[22;23;24;27;29;55;59mF");
    const cf = f.t.screen().row(0).cells[11];
    try expectEqual(false, cf.flags.bold);
    try expectEqual(false, cf.flags.dim);
    try expectEqual(false, cf.flags.italic);
    try expectEqual(false, cf.flags.inverse);
    try expectEqual(false, cf.flags.strike);
    try expectEqual(false, cf.flags.overline);
    try expectEqual(cell.Underline.none, cf.flags.underline);
    try expectEqual(cell.Color{}, f.t.extras.get(cf.extra).underline_color);

    // Out-of-range RGB is ignored
    f.feed("\x1b[0;38;2;300;0;0mG");
    try expectEqual(cell.Color{}, f.t.screen().row(0).cells[12].fg);
}

test "compliance: malformed ECMA-48 CSI/ESC intermediates and invalid OSC 52 base64" {
    var f = try Fixture.init(10, 4, 0);
    defer f.deinit();

    // Param after intermediate (CSI ! 5 p) must NOT trigger DECSTR
    f.feed("\x1b[2;3r\x1b[!5p");
    try expectEqual(@as(usize, 1), f.t.top);
    try expectEqual(@as(usize, 2), f.t.bot);

    // Double intermediate (CSI 1  q) must NOT change cursor style
    f.feed("\x1b[1  q");
    try expectEqual(@as(?@TypeOf(f.t.cursor_style.?), null), f.t.cursor_style);

    // Multi-intermediate ESC (ESC ! # 8) must NOT trigger DECALN
    f.feed("\x1b[2J\x1b[1;1HOK\x1b!#8");
    try f.expectRow(0, "OK");

    // OSC 52 with invalid base64 must not trigger clipboard_set or leave resized garbage
    f.t.features.osc52 = .copy_paste;
    f.feed("\x1b]52;c;!!!notbase64\x07");
    try expectEqual(false, f.t.events.clipboard_set);
    try expectEqual(@as(usize, 0), f.t.clipboard.items.len);
}

fn appendPngChunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), typ: *const [4]u8, data: []const u8) !void {
    var len_b: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_b, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len_b);
    try out.appendSlice(gpa, typ);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(typ);
    crc.update(data);
    var crc_b: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_b, crc.final(), .big);
    try out.appendSlice(gpa, &crc_b);
}

fn zlibStore(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &.{ 0x78, 0x01 }); // zlib header
    try out.append(gpa, 0x01); // BFINAL=1, BTYPE=00 (stored)
    var len_b: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_b, @intCast(raw.len), .little);
    try out.appendSlice(gpa, &len_b);
    std.mem.writeInt(u16, &len_b, ~@as(u16, @intCast(raw.len)), .little);
    try out.appendSlice(gpa, &len_b);
    try out.appendSlice(gpa, raw);
    var adler_b: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_b, std.hash.Adler32.hash(raw), .big);
    try out.appendSlice(gpa, &adler_b);
    return out.toOwnedSlice(gpa);
}

fn buildTestPng(gpa: std.mem.Allocator, color_type: u8, filter: u8, pixels: []const u8, bpp: usize, plte: ?[]const u8, trns: ?[]const u8) ![]u8 {
    const w: usize = 2;
    const h: usize = 2;
    const row_bytes = w * bpp;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    for (0..h) |y| {
        try raw.append(gpa, filter);
        const cur = pixels[y * row_bytes ..][0..row_bytes];
        const prev: ?[]const u8 = if (y > 0) pixels[(y - 1) * row_bytes ..][0..row_bytes] else null;
        for (0..row_bytes) |x| {
            const a: u8 = if (x >= bpp) cur[x - bpp] else 0;
            const b: u8 = if (prev) |pr| pr[x] else 0;
            const c: u8 = if (prev != null and x >= bpp) prev.?[x - bpp] else 0;
            const pred: u8 = switch (filter) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @intCast((@as(u16, a) + @as(u16, b)) >> 1),
                4 => blk: {
                    const p: i32 = @as(i32, a) + @as(i32, b) - @as(i32, c);
                    const pa = @abs(p - @as(i32, a));
                    const pb = @abs(p - @as(i32, b));
                    const pc = @abs(p - @as(i32, c));
                    if (pa <= pb and pa <= pc) break :blk a;
                    if (pb <= pc) break :blk b;
                    break :blk c;
                },
                else => unreachable,
            };
            try raw.append(gpa, cur[x] -% pred);
        }
    }
    const z = try zlibStore(gpa, raw.items);
    defer gpa.free(z);

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(gpa);
    try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = @splat(0);
    std.mem.writeInt(u32, ihdr[0..4], 2, .big);
    std.mem.writeInt(u32, ihdr[4..8], 2, .big);
    ihdr[8] = 8;
    ihdr[9] = color_type;
    try appendPngChunk(gpa, &png, "IHDR", &ihdr);
    if (plte) |p| try appendPngChunk(gpa, &png, "PLTE", p);
    if (trns) |tr| try appendPngChunk(gpa, &png, "tRNS", tr);
    try appendPngChunk(gpa, &png, "IDAT", z);
    try appendPngChunk(gpa, &png, "IEND", "");
    return png.toOwnedSlice(gpa);
}

test "compliance: PNG decoder handles all 5 color types and all 5 scanline filters" {
    const gpa = std.testing.allocator;
    const gray = [_]u8{ 10, 80, 160, 250 };
    const rgb = [_]u8{ 10, 20, 30, 40, 50, 60, 70, 80, 90, 200, 150, 100 };
    const idx = [_]u8{ 0, 1, 2, 1 };
    const plte = [_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255 };
    const trns = [_]u8{ 255, 128, 64 };
    const graya = [_]u8{ 10, 255, 80, 128, 160, 64, 250, 0 };
    const rgba = [_]u8{ 10, 20, 30, 255, 40, 50, 60, 200, 70, 80, 90, 100, 200, 150, 100, 50 };

    for (0..5) |flt_u| {
        const flt: u8 = @intCast(flt_u);
        // Type 0: Gray
        {
            const b = try buildTestPng(gpa, 0, flt, &gray, 1, null, null);
            defer gpa.free(b);
            const img = try graphics.decodePng(gpa, b);
            defer gpa.free(img.rgba);
            try expectEqualSlices(u8, &.{ 10, 10, 10, 255, 80, 80, 80, 255, 160, 160, 160, 255, 250, 250, 250, 255 }, img.rgba);
        }
        // Type 2: RGB
        {
            const b = try buildTestPng(gpa, 2, flt, &rgb, 3, null, null);
            defer gpa.free(b);
            const img = try graphics.decodePng(gpa, b);
            defer gpa.free(img.rgba);
            try expectEqualSlices(u8, &.{ 10, 20, 30, 255, 40, 50, 60, 255, 70, 80, 90, 255, 200, 150, 100, 255 }, img.rgba);
        }
        // Type 3: Indexed + PLTE + tRNS
        {
            const b = try buildTestPng(gpa, 3, flt, &idx, 1, &plte, &trns);
            defer gpa.free(b);
            const img = try graphics.decodePng(gpa, b);
            defer gpa.free(img.rgba);
            try expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 64, 0, 255, 0, 128 }, img.rgba);
        }
        // Type 4: Gray+Alpha
        {
            const b = try buildTestPng(gpa, 4, flt, &graya, 2, null, null);
            defer gpa.free(b);
            const img = try graphics.decodePng(gpa, b);
            defer gpa.free(img.rgba);
            try expectEqualSlices(u8, &.{ 10, 10, 10, 255, 80, 80, 80, 128, 160, 160, 160, 64, 250, 250, 250, 0 }, img.rgba);
        }
        // Type 6: RGBA
        {
            const b = try buildTestPng(gpa, 6, flt, &rgba, 4, null, null);
            defer gpa.free(b);
            const img = try graphics.decodePng(gpa, b);
            defer gpa.free(img.rgba);
            try expectEqualSlices(u8, &rgba, img.rgba);
        }
    }
}

const expectEqualSlices = std.testing.expectEqualSlices;
