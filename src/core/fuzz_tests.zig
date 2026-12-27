const std = @import("std");
const Terminal = @import("terminal.zig").Terminal;
const parser = @import("parser.zig");
const graphics = @import("graphics.zig");
const toml = @import("toml.zig");
const regex = @import("regex.zig");
const url = @import("url.zig");
const selection = @import("selection.zig");
const hints = @import("hints.zig");

fn makeTestPng(gpa: std.mem.Allocator, w: u32, h: u32, color_type: u8, bit_depth: u8, interlace: u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");

    const addChunk = struct {
        fn f(a: std.mem.Allocator, list: *std.ArrayList(u8), tag: *const [4]u8, body: []const u8) !void {
            var len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &len_buf, @intCast(body.len), .big);
            try list.appendSlice(a, &len_buf);
            try list.appendSlice(a, tag);
            try list.appendSlice(a, body);
            var crc = std.hash.Crc32.init();
            crc.update(tag);
            crc.update(body);
            var crc_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &crc_buf, crc.final(), .big);
            try list.appendSlice(a, &crc_buf);
        }
    }.f;

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = bit_depth;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = interlace;
    try addChunk(gpa, &out, "IHDR", &ihdr);
    try addChunk(gpa, &out, "IDAT", "\x78\x9c\x03\x00\x00\x00\x00\x01");
    try addChunk(gpa, &out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

test "fuzz: VT parser, terminal, resize, and hostile streams" {
    const gpa = std.testing.allocator;
    var t = try Terminal.init(gpa, 40, 12, 64);
    defer t.deinit();
    t.graphics.max_bytes = 256 * 1024;
    var p: parser.Parser = .{ .gpa = gpa };
    defer p.deinit();

    // Explicit hostile payloads
    const long_line = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(long_line);
    @memset(long_line, 'A');
    p.feed(&t, long_line);
    p.feed(&t, "\r\n");

    // 2,000 combining marks on one cell
    p.feed(&t, "e");
    for (0..2000) |_| p.feed(&t, "\xcc\x81");
    p.feed(&t, "\r\n");

    // Huge unterminated OSC / DCS / APC followed by ST recovery
    p.feed(&t, "\x1b]0;");
    p.feed(&t, long_line);
    p.feed(&t, "\x1b\\OK_AFTER_OSC\r\n");

    p.feed(&t, "\x1bP");
    p.feed(&t, long_line);
    p.feed(&t, "\x1b\\OK_AFTER_DCS\r\n");

    p.feed(&t, "\x1b_G");
    p.feed(&t, long_line);
    p.feed(&t, "\x1b\\OK_AFTER_APC\r\n");

    try std.testing.expect(t.cur.pos.x < t.screen().cols);
    try std.testing.expect(t.cur.pos.y < t.screen().lines);

    // Deterministic mutation fuzzing across 1,500 random VT streams with chunk splits and resizes
    var prng = std.Random.DefaultPrng.init(0x5a7e_f00d);
    const rng = prng.random();
    const prefixes = [_][]const u8{
        "\x1b[", "\x1b[?", "\x1b[>", "\x1b]", "\x1b]8;;", "\x1b]52;c;", "\x1b]133;",
        "\x1b]9;", "\x1b]99;", "\x1b]777;", "\x1bP", "\x1bPq", "\x1b_G", "\x1b(", "\x1b#",
        "\x9b", "\x1b\\", "\x07", "\r\n", "\x0e", "\x0f", "\x1b7", "\x1b8",
    };
    const nums = [_][]const u8{ "0", "1", "2", "4", "8", "32", "255", "1049", "2026", "2027", "2031", "2048", "65535", "999999" };
    const utf8_bits = [_][]const u8{
        "\xe4\xb8\xad", // CJK 中
        "\xcc\x81", // combining acute
        "\xf0\x9f\x91\xa8\xe2\x80\x8d\xf0\x9f\x92\xbb", // ZWJ 👨‍💻
        "\xf0\x9f\x87\xba\xf0\x9f\x87\xa6", // flag 🇺🇦
        "\x80\xff\xc0\xaf\xe0\x80", // invalid UTF-8
        "\xd0\x9f\xd1\x80\xd0\xb8", // Cyrillic При
        "https://example.com/a?b=1&c=2",
    };
    const finals = "ABCDEFGHJKMPSTXZmnhlqrsu~@;:,";

    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);

    for (0..1500) |iter| {
        stream.clearRetainingCapacity();
        const pieces = 2 + rng.uintLessThan(usize, 14);
        for (0..pieces) |_| {
            switch (rng.uintLessThan(u8, 6)) {
                0 => try stream.appendSlice(gpa, prefixes[rng.uintLessThan(usize, prefixes.len)]),
                1 => try stream.appendSlice(gpa, nums[rng.uintLessThan(usize, nums.len)]),
                2 => try stream.appendSlice(gpa, utf8_bits[rng.uintLessThan(usize, utf8_bits.len)]),
                3 => try stream.append(gpa, finals[rng.uintLessThan(usize, finals.len)]),
                4 => try stream.append(gpa, rng.int(u8)),
                else => {
                    var tmp: [8]u8 = undefined;
                    rng.bytes(&tmp);
                    try stream.appendSlice(gpa, tmp[0 .. 1 + rng.uintLessThan(usize, tmp.len)]);
                },
            }
        }
        // Feed in random small chunks to stress UTF-8 and escape boundary handling
        var off: usize = 0;
        while (off < stream.items.len) {
            const step = 1 + rng.uintLessThan(usize, 19);
            const end = @min(stream.items.len, off + step);
            p.feed(&t, stream.items[off..end]);
            off = end;
        }
        t.reply.clearRetainingCapacity();
        t.events = .{};

        if (iter % 25 == 0) {
            const nc = 2 + rng.uintLessThan(usize, 119);
            const nl = 1 + rng.uintLessThan(usize, 44);
            try t.resize(nc, nl);
        }
        try std.testing.expect(t.cur.pos.x < t.screen().cols);
        try std.testing.expect(t.cur.pos.y < t.screen().lines);
        try std.testing.expect(t.graphics.total_bytes <= t.graphics.max_bytes);
    }
}

test "fuzz: PNG, Sixel, and Kitty graphics decoders" {
    const gpa = std.testing.allocator;

    // 1. Sixel adversarial cases
    const sixel_cases = [_][]const u8{
        "",
        "\"1;1;200;200",
        "\"1;1;200;200#0!10~",
        "\"1;1;0;0#0~",
        "\"1;1;99999;99999#0~",
        "#0;2;100;0;100#0!99999999~",
        "#99999;2;100;100;100#99999~",
        "!-5~",
        "$----####\"\"\"~~~",
        "q#0;1;999;999;999!8192~-!8192~",
    };
    for (sixel_cases) |sc| {
        if (graphics.decodeSixel(gpa, sc)) |img| {
            gpa.free(img.rgba);
        } else |_| {}
    }

    var prng = std.Random.DefaultPrng.init(0x9a41_c0de);
    const rng = prng.random();
    var buf: [256]u8 = undefined;
    const sixel_alpha = "0123456789;\"#!-?$~ABCDEFGH{}@[]^_`";
    for (0..500) |_| {
        const len = rng.uintLessThan(usize, buf.len);
        for (0..len) |i| buf[i] = sixel_alpha[rng.uintLessThan(usize, sixel_alpha.len)];
        if (graphics.decodeSixel(gpa, buf[0..len])) |img| {
            gpa.free(img.rgba);
        } else |_| {}
    }

    // 2. PNG adversarial headers & mutations
    const png_combos = [_]struct { w: u32, h: u32, ct: u8, bd: u8, il: u8 }{
        .{ .w = 0, .h = 1, .ct = 6, .bd = 8, .il = 0 },
        .{ .w = 1, .h = 0, .ct = 6, .bd = 8, .il = 0 },
        .{ .w = 8193, .h = 1, .ct = 6, .bd = 8, .il = 0 },
        .{ .w = 65535, .h = 65535, .ct = 6, .bd = 8, .il = 0 },
        .{ .w = 0xFFFFFFFF, .h = 2, .ct = 6, .bd = 8, .il = 0 },
        .{ .w = 4, .h = 4, .ct = 3, .bd = 8, .il = 0 }, // missing PLTE
        .{ .w = 4, .h = 4, .ct = 2, .bd = 8, .il = 1 }, // interlaced
        .{ .w = 4, .h = 4, .ct = 99, .bd = 8, .il = 0 },
        .{ .w = 4, .h = 4, .ct = 6, .bd = 16, .il = 0 },
        .{ .w = 4, .h = 4, .ct = 0, .bd = 1, .il = 0 },
    };
    for (png_combos) |pc| {
        const png = try makeTestPng(gpa, pc.w, pc.h, pc.ct, pc.bd, pc.il);
        defer gpa.free(png);
        if (graphics.decodePng(gpa, png)) |img| {
            gpa.free(img.rgba);
        } else |_| {}
    }
    const base_png = try makeTestPng(gpa, 2, 2, 6, 8, 0);
    defer gpa.free(base_png);
    const mut_png = try gpa.dupe(u8, base_png);
    defer gpa.free(mut_png);
    for (0..500) |_| {
        @memcpy(mut_png, base_png);
        const flips = 1 + rng.uintLessThan(usize, 6);
        for (0..flips) |_| {
            mut_png[rng.uintLessThan(usize, mut_png.len)] ^= rng.int(u8);
        }
        const trunc = rng.uintLessThan(usize, mut_png.len + 1);
        if (graphics.decodePng(gpa, mut_png[0..trunc])) |img| {
            gpa.free(img.rgba);
        } else |_| {}
    }

    // 3. Kitty graphics adversarial payloads
    var store: graphics.Store = .{ .max_bytes = 256 * 1024 };
    defer store.deinit(gpa);
    const kitty_cases = [_][]const u8{
        "",
        "Ga=T,f=999,s=1,v=1;AAAA",
        "Ga=T,f=32,s=0,v=1;AAAA",
        "Ga=T,f=32,s=99999,v=99999;AAAA",
        "Ga=T,f=32,o=z,s=2,v=2;eJxzz",
        "Ga=T,f=32,s=2,v=2,x=99,y=99,w=99,h=99;AAAAAAAAAAAAAAAAAAAAAA==",
        "Ga=T,f=32,s=2,v=2,c=99999,r=99999;AAAAAAAAAAAAAAAAAAAAAA==",
        "Ga=T,f=32,s=1,v=1,m=1;AA",
        "Gm=1;!!!NOT_BASE64!!!",
        "Gm=0;AA==",
        "Ga=d,d=a",
        "Ga=d,d=i,i=999",
        "Ga=d,d=c",
        "Ga=d,d=p,x=999,y=999",
        "Ga=d,d=x,x=999",
        "Ga=d,d=y,y=999",
        "Ga=d,d=z,z=-1",
        "Ga=q,f=24,s=1,v=1;!!!!",
    };
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    for (kitty_cases) |kc| {
        reply.clearRetainingCapacity();
        _ = store.handleKitty(gpa, kc, 0, 0, &reply);
        try std.testing.expect(store.total_bytes <= store.max_bytes);
    }
    const kitty_alpha = "GaTfsvxymcrdipzqot=0123456789,;AZaz+/=-";
    for (0..500) |_| {
        const len = 1 + rng.uintLessThan(usize, 180);
        buf[0] = 'G';
        for (1..len) |i| buf[i] = kitty_alpha[rng.uintLessThan(usize, kitty_alpha.len)];
        reply.clearRetainingCapacity();
        _ = store.handleKitty(gpa, buf[0..len], rng.uintLessThan(u64, 10), rng.uintLessThan(usize, 80), &reply);
        try std.testing.expect(store.total_bytes <= store.max_bytes);
    }
}

test "fuzz: TOML parser and regex engine" {
    const gpa = std.testing.allocator;

    // 1. TOML hostile inputs + mutations
    const toml_cases = [_][]const u8{
        "",
        "[a.b.c.d.e.f.g.h.i.j.k.l.m.n.o.p]\nx=1",
        "[[[[[[]]]]]]",
        "a = \"unterminated\n",
        "a = \"\\uZZZZ\"",
        "a = \"\\UFFFFFFFF\"",
        "a = 999999999999999999999999999999999999",
        "[a]\nx=1\n[a]\nx=2\n",
        "a = { b = { c = { d = [1, 2, 3, ] } } }",
        "a = '''unterminated",
        "key\x00name = \"val\x00ue\"",
        "[modules.hints]\nrules = [{ regex = \"a\", action = \"copy\" }]",
    };
    for (toml_cases) |tc| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var p: toml.Parser = .{ .arena = arena.allocator(), .s = tc };
        _ = p.parse() catch {};
    }

    var prng = std.Random.DefaultPrng.init(0x7031_babe);
    const rng = prng.random();
    const toml_tokens = [_][]const u8{
        "[", "]", "[[", "]]", "{", "}", "=", ".", ",", "\"", "'", "\n", "a", "b", "0", "1", "true", "false", "\\u0041", "#", " ", "\x00",
    };
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(gpa);
    for (0..800) |_| {
        doc.clearRetainingCapacity();
        const n = rng.uintLessThan(usize, 40);
        for (0..n) |_| try doc.appendSlice(gpa, toml_tokens[rng.uintLessThan(usize, toml_tokens.len)]);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var p: toml.Parser = .{ .arena = arena.allocator(), .s = doc.items };
        _ = p.parse() catch {};
    }

    // 2. Regex hostile patterns + mutations
    const regex_cases = [_][]const u8{
        "",
        "(((((((((a)))))))))",
        "a**",
        "a++",
        "a??",
        ".*.*.*.*.*.*.*.*.*",
        "[a-",
        "[^",
        "\\",
        "a{999999999}",
        "a{5,2}",
        "(?:a|b|c){100}",
        "a\x00b",
        "\xff\xfe",
        "Привіт[а-яА-Я]*",
    };
    const sample = "hello Привіт 192.168.1.1 TICKET-1234 aaaaaabbbbb";
    for (regex_cases) |pat| {
        if (regex.Regex.compile(pat, false)) |re| {
            _ = re.matchAt(sample, 0);
        } else |_| {}
    }
    const re_alpha = "ab.*+?()[]|{}0123456789\\^$-:dwsDWS";
    var pbuf: [64]u8 = undefined;
    for (0..500) |_| {
        const len = rng.uintLessThan(usize, pbuf.len);
        for (0..len) |i| pbuf[i] = re_alpha[rng.uintLessThan(usize, re_alpha.len)];
        if (regex.Regex.compile(pbuf[0..len], rng.boolean())) |re| {
            _ = re.matchAt(sample, rng.uintLessThan(usize, sample.len));
        } else |_| {}
    }
}

test "fuzz: URL scan, hints, and selection over mutated grids" {
    const gpa = std.testing.allocator;
    var t = try Terminal.init(gpa, 24, 8, 32);
    defer t.deinit();
    var p: parser.Parser = .{ .gpa = gpa };
    defer p.deinit();

    p.feed(&t, "https://example.com/very/long/wrapped/path?foo=bar&baz=123\r\n");
    p.feed(&t, "中文テスト e\xcc\x81 👨‍👩‍👧 src/main.zig:42:10 192.168.1.42\r\n");
    p.feed(&t, "a45c984c1234 550e8400-e29b-41d4-a716-446655440000\r\n");

    const g = t.screen();
    var ll = try url.buildLogicalLine(gpa, g, 0);
    ll.deinit(gpa);

    var found_hints: std.ArrayList(hints.Hit) = .empty;
    defer {
        hints.clearHits(gpa, &found_hints);
        found_hints.deinit(gpa);
    }
    try hints.collectWithOptions(gpa, &t, 0, g.lines, .all, .{}, &found_hints);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for ([_]selection.Kind{ .simple, .word, .line, .block }) |kind| {
        var sel = selection.Selection.init(g, kind, .{ .row = g.evicted, .x = 2 }, selection.default_separators);
        sel.update(g, .{ .row = g.evicted + g.len -| 1, .x = g.cols -| 1 }, selection.default_separators);
        out.clearRetainingCapacity();
        try sel.text(gpa, g, &t.extras, &out);
    }

    try t.resize(5, 4);
    const g2 = t.screen();
    var sel2 = selection.Selection.init(g2, .word, .{ .row = g2.evicted, .x = 0 }, selection.default_separators);
    sel2.update(g2, .{ .row = g2.evicted + g2.len -| 1, .x = g2.cols -| 1 }, selection.default_separators);
    out.clearRetainingCapacity();
    try sel2.text(gpa, g2, &t.extras, &out);
}
