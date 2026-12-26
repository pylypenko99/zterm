//! Built-in pixel-exact rasteriser for Unicode Box Drawing (U+2500..U+257F),
//! Block Elements (U+2580..U+259F), and Powerline symbols (U+E0B0..U+E0BF).
const std = @import("std");
const Bitmap = @import("root.zig").Bitmap;

pub const Options = struct {
    enabled: bool = true,
    box_drawing: bool = true,
    block_elements: bool = true,
    powerline: bool = true,
};

pub inline fn isBox(cp: u21) bool {
    return (cp >= 0x2500 and cp <= 0x259f) or (cp >= 0xe0b0 and cp <= 0xe0bf);
}

pub inline fn isBoxWith(cp: u21, opts: Options) bool {
    if (!opts.enabled) return false;
    if (cp >= 0x2500 and cp <= 0x257f) return opts.box_drawing;
    if (cp >= 0x2580 and cp <= 0x259f) return opts.block_elements;
    if (cp >= 0xe0b0 and cp <= 0xe0bf) return opts.powerline;
    return false;
}

const Weight = enum(u2) { none, light, heavy, double };
const Box = struct { left: Weight = .none, right: Weight = .none, up: Weight = .none, down: Weight = .none };

fn setPix(buf: []u8, cw: u32, x: u32, y: u32, val: u8) void {
    const i = (y * cw + x) * 3;
    buf[i] = val;
    buf[i + 1] = val;
    buf[i + 2] = val;
}

fn fillRect(buf: []u8, cw: u32, ch: u32, x0_in: i32, y0_in: i32, x1_in: i32, y1_in: i32, val: u8) void {
    const x0: u32 = @intCast(std.math.clamp(x0_in, 0, @as(i32, @intCast(cw))));
    const y0: u32 = @intCast(std.math.clamp(y0_in, 0, @as(i32, @intCast(ch))));
    const x1: u32 = @intCast(std.math.clamp(x1_in, 0, @as(i32, @intCast(cw))));
    const y1: u32 = @intCast(std.math.clamp(y1_in, 0, @as(i32, @intCast(ch))));
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) setPix(buf, cw, x, y, val);
    }
}

fn drawLine(buf: []u8, cw: u32, ch: u32, x0: i32, y0: i32, x1: i32, y1: i32, thick: i32) void {
    const dx = @abs(x1 - x0);
    const dy = @abs(y1 - y0);
    const steps: i32 = @intCast(@max(dx, dy));
    if (steps == 0) {
        fillRect(buf, cw, ch, x0, y0, x0 + thick, y0 + thick, 255);
        return;
    }
    const half = @divTrunc(thick, 2);
    var i: i32 = 0;
    while (i <= steps) : (i += 1) {
        const x = x0 + @divTrunc((x1 - x0) * i, steps);
        const y = y0 + @divTrunc((y1 - y0) * i, steps);
        fillRect(buf, cw, ch, x - half, y - half, x - half + thick, y - half + thick, 255);
    }
}

fn boxSpec(cp: u21) ?Box {
    return switch (cp) {
        0x2500 => .{ .left = .light, .right = .light },
        0x2501 => .{ .left = .heavy, .right = .heavy },
        0x2502 => .{ .up = .light, .down = .light },
        0x2503 => .{ .up = .heavy, .down = .heavy },
        0x250c => .{ .right = .light, .down = .light },
        0x250d => .{ .right = .heavy, .down = .light },
        0x250e => .{ .right = .light, .down = .heavy },
        0x250f => .{ .right = .heavy, .down = .heavy },
        0x2510 => .{ .left = .light, .down = .light },
        0x2511 => .{ .left = .heavy, .down = .light },
        0x2512 => .{ .left = .light, .down = .heavy },
        0x2513 => .{ .left = .heavy, .down = .heavy },
        0x2514 => .{ .right = .light, .up = .light },
        0x2515 => .{ .right = .heavy, .up = .light },
        0x2516 => .{ .right = .light, .up = .heavy },
        0x2517 => .{ .right = .heavy, .up = .heavy },
        0x2518 => .{ .left = .light, .up = .light },
        0x2519 => .{ .left = .heavy, .up = .light },
        0x251a => .{ .left = .light, .up = .heavy },
        0x251b => .{ .left = .heavy, .up = .heavy },
        0x251c => .{ .up = .light, .down = .light, .right = .light },
        0x251d => .{ .up = .light, .down = .light, .right = .heavy },
        0x251e => .{ .up = .heavy, .down = .light, .right = .light },
        0x251f => .{ .up = .light, .down = .heavy, .right = .light },
        0x2520 => .{ .up = .heavy, .down = .heavy, .right = .light },
        0x2521 => .{ .up = .heavy, .down = .light, .right = .heavy },
        0x2522 => .{ .up = .light, .down = .heavy, .right = .heavy },
        0x2523 => .{ .up = .heavy, .down = .heavy, .right = .heavy },
        0x2524 => .{ .up = .light, .down = .light, .left = .light },
        0x2525 => .{ .up = .light, .down = .light, .left = .heavy },
        0x2526 => .{ .up = .heavy, .down = .light, .left = .light },
        0x2527 => .{ .up = .light, .down = .heavy, .left = .light },
        0x2528 => .{ .up = .heavy, .down = .heavy, .left = .light },
        0x2529 => .{ .up = .heavy, .down = .light, .left = .heavy },
        0x252a => .{ .up = .light, .down = .heavy, .left = .heavy },
        0x252b => .{ .up = .heavy, .down = .heavy, .left = .heavy },
        0x252c => .{ .left = .light, .right = .light, .down = .light },
        0x252d => .{ .left = .heavy, .right = .light, .down = .light },
        0x252e => .{ .left = .light, .right = .heavy, .down = .light },
        0x252f => .{ .left = .heavy, .right = .heavy, .down = .light },
        0x2530 => .{ .left = .light, .right = .light, .down = .heavy },
        0x2531 => .{ .left = .heavy, .right = .light, .down = .heavy },
        0x2532 => .{ .left = .light, .right = .heavy, .down = .heavy },
        0x2533 => .{ .left = .heavy, .right = .heavy, .down = .heavy },
        0x2534 => .{ .left = .light, .right = .light, .up = .light },
        0x2535 => .{ .left = .heavy, .right = .light, .up = .light },
        0x2536 => .{ .left = .light, .right = .heavy, .up = .light },
        0x2537 => .{ .left = .heavy, .right = .heavy, .up = .light },
        0x2538 => .{ .left = .light, .right = .light, .up = .heavy },
        0x2539 => .{ .left = .heavy, .right = .light, .up = .heavy },
        0x253a => .{ .left = .light, .right = .heavy, .up = .heavy },
        0x253b => .{ .left = .heavy, .right = .heavy, .up = .heavy },
        0x253c => .{ .left = .light, .right = .light, .up = .light, .down = .light },
        0x253d => .{ .left = .heavy, .right = .light, .up = .light, .down = .light },
        0x253e => .{ .left = .light, .right = .heavy, .up = .light, .down = .light },
        0x253f => .{ .left = .heavy, .right = .heavy, .up = .light, .down = .light },
        0x2540 => .{ .left = .light, .right = .light, .up = .heavy, .down = .light },
        0x2541 => .{ .left = .light, .right = .light, .up = .light, .down = .heavy },
        0x2542 => .{ .left = .light, .right = .light, .up = .heavy, .down = .heavy },
        0x254b => .{ .left = .heavy, .right = .heavy, .up = .heavy, .down = .heavy },
        // Double lines & junctions
        0x2550 => .{ .left = .double, .right = .double },
        0x2551 => .{ .up = .double, .down = .double },
        0x2552 => .{ .right = .double, .down = .light },
        0x2553 => .{ .right = .light, .down = .double },
        0x2554 => .{ .right = .double, .down = .double },
        0x2555 => .{ .left = .double, .down = .light },
        0x2556 => .{ .left = .light, .down = .double },
        0x2557 => .{ .left = .double, .down = .double },
        0x2558 => .{ .right = .double, .up = .light },
        0x2559 => .{ .right = .light, .up = .double },
        0x255a => .{ .right = .double, .up = .double },
        0x255b => .{ .left = .double, .up = .light },
        0x255c => .{ .left = .light, .up = .double },
        0x255d => .{ .left = .double, .up = .double },
        0x255e => .{ .up = .light, .down = .light, .right = .double },
        0x255f => .{ .up = .double, .down = .double, .right = .light },
        0x2560 => .{ .up = .double, .down = .double, .right = .double },
        0x2561 => .{ .up = .light, .down = .light, .left = .double },
        0x2562 => .{ .up = .double, .down = .double, .left = .light },
        0x2563 => .{ .up = .double, .down = .double, .left = .double },
        0x2564 => .{ .left = .double, .right = .double, .down = .light },
        0x2565 => .{ .left = .light, .right = .light, .down = .double },
        0x2566 => .{ .left = .double, .right = .double, .down = .double },
        0x2567 => .{ .left = .double, .right = .double, .up = .light },
        0x2568 => .{ .left = .light, .right = .light, .up = .double },
        0x2569 => .{ .left = .double, .right = .double, .up = .double },
        0x256a => .{ .left = .double, .right = .double, .up = .light, .down = .light },
        0x256b => .{ .left = .light, .right = .light, .up = .double, .down = .double },
        0x256c => .{ .left = .double, .right = .double, .up = .double, .down = .double },
        // Rounded corners (mapped cleanly to connected light corners)
        0x256d => .{ .right = .light, .down = .light },
        0x256e => .{ .left = .light, .down = .light },
        0x256f => .{ .left = .light, .up = .light },
        0x2570 => .{ .right = .light, .up = .light },
        // Half lines
        0x2574 => .{ .left = .light },
        0x2575 => .{ .up = .light },
        0x2576 => .{ .right = .light },
        0x2577 => .{ .down = .light },
        0x2578 => .{ .left = .heavy },
        0x2579 => .{ .up = .heavy },
        0x257a => .{ .right = .heavy },
        0x257b => .{ .down = .heavy },
        0x257c => .{ .left = .light, .right = .heavy },
        0x257d => .{ .up = .light, .down = .heavy },
        0x257e => .{ .left = .heavy, .right = .light },
        0x257f => .{ .up = .heavy, .down = .light },
        else => null,
    };
}

pub fn rasterize(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), cp: u21, cw: u32, ch: u32, baseline: i32) !?Bitmap {
    if (cw == 0 or ch == 0) return null;
    try buf.resize(gpa, cw * ch * 3);
    @memset(buf.items, 0);
    const out = buf.items;
    const iw: i32 = @intCast(cw);
    const ih: i32 = @intCast(ch);
    const lt: i32 = @max(1, @divTrunc(iw + 4, 8));
    const ht: i32 = lt * 2;
    const mx: i32 = @divTrunc(iw - lt, 2);
    const my: i32 = @divTrunc(ih - lt, 2);
    const hmx: i32 = @divTrunc(iw - ht, 2);
    const hmy: i32 = @divTrunc(ih - ht, 2);
    const gap: i32 = lt;

    if (cp >= 0xe0b0 and cp <= 0xe0bf) {
        rasterizePowerline(out, cp, cw, ch);
        return .{ .x = 0, .y = -baseline, .w = cw, .h = ch, .data = out };
    }

    if (cp >= 0x2580 and cp <= 0x259f) {
        switch (cp) {
            0x2580 => fillRect(out, cw, ch, 0, 0, iw, @divTrunc(ih, 2), 255), // upper half
            0x2581...0x2588 => { // lower 1/8 .. full block
                const num: i32 = @intCast(cp - 0x2580);
                const top = ih - @divTrunc(ih * num + 4, 8);
                fillRect(out, cw, ch, 0, top, iw, ih, 255);
            },
            0x2589...0x258f => { // left 7/8 .. 1/8
                const num: i32 = @intCast(0x2590 - cp);
                const right = @divTrunc(iw * num + 4, 8);
                fillRect(out, cw, ch, 0, 0, right, ih, 255);
            },
            0x2590 => fillRect(out, cw, ch, @divTrunc(iw, 2), 0, iw, ih, 255), // right half
            0x2591, 0x2592, 0x2593 => { // shades
                const val: u8 = switch (cp) {
                    0x2591 => 64,
                    0x2592 => 128,
                    else => 192,
                };
                fillRect(out, cw, ch, 0, 0, iw, ih, val);
            },
            0x2594 => fillRect(out, cw, ch, 0, 0, iw, @max(1, @divTrunc(ih, 8)), 255), // upper 1/8
            0x2595 => fillRect(out, cw, ch, iw - @max(1, @divTrunc(iw, 8)), 0, iw, ih, 255), // right 1/8
            // Quadrant blocks
            0x2596...0x259f => {
                const q = switch (cp) {
                    0x2596 => @as(u4, 0b0100), // LL
                    0x2597 => @as(u4, 0b1000), // LR
                    0x2598 => @as(u4, 0b0001), // UL
                    0x2599 => @as(u4, 0b1101), // UL+LL+LR
                    0x259a => @as(u4, 0b1001), // UL+LR
                    0x259b => @as(u4, 0b0111), // UL+UR+LL
                    0x259c => @as(u4, 0b1011), // UL+UR+LR
                    0x259d => @as(u4, 0b0010), // UR
                    0x259e => @as(u4, 0b0110), // UR+LL
                    0x259f => @as(u4, 0b1110), // UR+LL+LR
                    else => unreachable,
                };
                const hx = @divTrunc(iw, 2);
                const hy = @divTrunc(ih, 2);
                if (q & 1 != 0) fillRect(out, cw, ch, 0, 0, hx, hy, 255);
                if (q & 2 != 0) fillRect(out, cw, ch, hx, 0, iw, hy, 255);
                if (q & 4 != 0) fillRect(out, cw, ch, 0, hy, hx, ih, 255);
                if (q & 8 != 0) fillRect(out, cw, ch, hx, hy, iw, ih, 255);
            },
            else => return null,
        }
        return .{ .x = 0, .y = -baseline, .w = cw, .h = ch, .data = out };
    }

    if (cp == 0x2571 or cp == 0x2572 or cp == 0x2573) {
        if (cp == 0x2571 or cp == 0x2573) drawLine(out, cw, ch, 0, ih - 1, iw - 1, 0, lt);
        if (cp == 0x2572 or cp == 0x2573) drawLine(out, cw, ch, 0, 0, iw - 1, ih - 1, lt);
        return .{ .x = 0, .y = -baseline, .w = cw, .h = ch, .data = out };
    }

    // Dashed box lines
    if (cp >= 0x2504 and cp <= 0x250b) {
        const heavy = (cp & 1) == 1;
        const vert = cp == 0x2506 or cp == 0x2507 or cp == 0x250a or cp == 0x250b;
        const t = if (heavy) ht else lt;
        const dashes: i32 = if (cp >= 0x2508) 4 else 3;
        var k: i32 = 0;
        while (k < dashes) : (k += 1) {
            if (vert) {
                const y0 = @divTrunc(ih * k, dashes);
                const y1 = @divTrunc(ih * (k * 2 + 1), dashes * 2) + 1;
                fillRect(out, cw, ch, if (heavy) hmx else mx, y0, (if (heavy) hmx else mx) + t, y1, 255);
            } else {
                const x0 = @divTrunc(iw * k, dashes);
                const x1 = @divTrunc(iw * (k * 2 + 1), dashes * 2) + 1;
                fillRect(out, cw, ch, x0, if (heavy) hmy else my, x1, (if (heavy) hmy else my) + t, 255);
            }
        }
        return .{ .x = 0, .y = -baseline, .w = cw, .h = ch, .data = out };
    }

    const b = boxSpec(cp) orelse return null;
    const x_end = @divTrunc(iw + lt, 2);
    const y_end = @divTrunc(ih + lt, 2);

    // Horizontal arms
    switch (b.left) {
        .none => {},
        .light => fillRect(out, cw, ch, 0, my, x_end, my + lt, 255),
        .heavy => fillRect(out, cw, ch, 0, hmy, @divTrunc(iw + ht, 2), hmy + ht, 255),
        .double => {
            const top = my - gap;
            const bot = my + gap;
            const rx = if (b.up == .double or b.down == .double) mx + lt + gap else x_end;
            fillRect(out, cw, ch, 0, top, rx, top + lt, 255);
            fillRect(out, cw, ch, 0, bot, rx, bot + lt, 255);
        },
    }
    switch (b.right) {
        .none => {},
        .light => fillRect(out, cw, ch, mx, my, iw, my + lt, 255),
        .heavy => fillRect(out, cw, ch, hmx, hmy, iw, hmy + ht, 255),
        .double => {
            const top = my - gap;
            const bot = my + gap;
            const lx = if (b.up == .double or b.down == .double) mx - gap else mx;
            fillRect(out, cw, ch, lx, top, iw, top + lt, 255);
            fillRect(out, cw, ch, lx, bot, iw, bot + lt, 255);
        },
    }
    // Vertical arms
    switch (b.up) {
        .none => {},
        .light => fillRect(out, cw, ch, mx, 0, mx + lt, y_end, 255),
        .heavy => fillRect(out, cw, ch, hmx, 0, hmx + ht, @divTrunc(ih + ht, 2), 255),
        .double => {
            const lx = mx - gap;
            const rx = mx + gap;
            const by = if (b.left == .double or b.right == .double) my + lt + gap else y_end;
            fillRect(out, cw, ch, lx, 0, lx + lt, by, 255);
            fillRect(out, cw, ch, rx, 0, rx + lt, by, 255);
        },
    }
    switch (b.down) {
        .none => {},
        .light => fillRect(out, cw, ch, mx, my, mx + lt, ih, 255),
        .heavy => fillRect(out, cw, ch, hmx, hmy, hmx + ht, ih, 255),
        .double => {
            const lx = mx - gap;
            const rx = mx + gap;
            const ty = if (b.left == .double or b.right == .double) my - gap else my;
            fillRect(out, cw, ch, lx, ty, lx + lt, ih, 255);
            fillRect(out, cw, ch, rx, ty, rx + lt, ih, 255);
        },
    }

    return .{ .x = 0, .y = -baseline, .w = cw, .h = ch, .data = out };
}

fn powerlineInside(cp: u21, u: f32, v: f32, stroke: f32) bool {
    // u, v in [0, 1] across the cell.
    return switch (cp) {
        0xe0b0 => u <= 1.0 - @abs(2.0 * v - 1.0), // right solid triangle
        0xe0b1 => @abs(u - (1.0 - @abs(2.0 * v - 1.0))) <= stroke, // right thin chevron
        0xe0b2 => u >= @abs(2.0 * v - 1.0), // left solid triangle
        0xe0b3 => @abs(u - @abs(2.0 * v - 1.0)) <= stroke, // left thin chevron
        0xe0b4 => blk: { // right solid semicircle
            const dy = (v - 0.5) * 2.0;
            break :blk u * u + dy * dy <= 1.0;
        },
        0xe0b5 => blk: { // right thin arc
            const dy = (v - 0.5) * 2.0;
            const d = @sqrt(u * u + dy * dy);
            break :blk @abs(d - (1.0 - stroke * 0.5)) <= stroke;
        },
        0xe0b6 => blk: { // left solid semicircle
            const dx = 1.0 - u;
            const dy = (v - 0.5) * 2.0;
            break :blk dx * dx + dy * dy <= 1.0;
        },
        0xe0b7 => blk: { // left thin arc
            const dx = 1.0 - u;
            const dy = (v - 0.5) * 2.0;
            const d = @sqrt(dx * dx + dy * dy);
            break :blk @abs(d - (1.0 - stroke * 0.5)) <= stroke;
        },
        0xe0b8 => u <= v, // lower-left solid triangle
        0xe0b9 => @abs(u - v) <= stroke, // diagonal backslash thin
        0xe0ba => u >= 1.0 - v, // lower-right solid triangle
        0xe0bb => @abs(u - (1.0 - v)) <= stroke, // diagonal slash thin
        0xe0bc => u <= 1.0 - v, // upper-left solid triangle
        0xe0bd => @abs(u - (1.0 - v)) <= stroke, // upper-left diagonal thin
        0xe0be => u >= v, // upper-right solid triangle
        0xe0bf => @abs(u - v) <= stroke, // upper-right diagonal thin
        else => false,
    };
}

fn rasterizePowerline(out: []u8, cp: u21, cw: u32, ch: u32) void {
    const fw: f32 = @floatFromInt(cw);
    const fh: f32 = @floatFromInt(ch);
    const stroke: f32 = @max(0.06, 1.0 / @max(fw, 1.0));
    const sub: usize = 4;
    const inv_sub: f32 = 1.0 / @as(f32, @floatFromInt(sub));
    const inv_total: f32 = 255.0 / @as(f32, @floatFromInt(sub * sub));
    for (0..ch) |y| {
        for (0..cw) |x| {
            var hits: u32 = 0;
            for (0..sub) |sy| {
                const v = (@as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(sy)) + 0.5) * inv_sub) / fh;
                for (0..sub) |sx| {
                    const u = (@as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(sx)) + 0.5) * inv_sub) / fw;
                    if (powerlineInside(cp, u, v, stroke)) hits += 1;
                }
            }
            const cov: u8 = @intFromFloat(@min(255.0, @round(@as(f32, @floatFromInt(hits)) * inv_total)));
            setPix(out, cw, @intCast(x), @intCast(y), cov);
        }
    }
}
