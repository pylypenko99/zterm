//! VT escape sequence parser with a vectorised path for plain text.
//! `handler` provides: printAscii, print, execute, csi, esc, osc, dcs, apc.
const std = @import("std");

pub const Csi = struct {
    params: []const u16,
    /// Bit i is set when params[i] was introduced by ':' (a sub-parameter).
    sub: u32,
    /// Private marker ('?', '>', '<', '=') or 0.
    prefix: u8,
    /// Intermediate byte (0x20..0x2f) or 0.
    inter: u8,
    final: u8,

    /// Parameter i, with absent and zero values replaced by `default`.
    pub fn get(c: Csi, i: usize, default: u16) u16 {
        return if (i < c.params.len and c.params[i] != 0) c.params[i] else default;
    }
    pub fn isSub(c: Csi, i: usize) bool {
        return i < c.params.len and (c.sub >> @intCast(i)) & 1 == 1;
    }
};

/// Length of the leading run of printable ASCII (0x20..0x7e).
pub fn asciiRun(s: []const u8) usize {
    const N = std.simd.suggestVectorLength(u8) orelse 16;
    const V = @Vector(N, u8);
    const Mask = @Int(.unsigned, N);
    var i: usize = 0;
    while (i + N <= s.len) : (i += N) {
        const v: V = s[i..][0..N].*;
        // Wrapping subtraction folds both range checks into one comparison.
        const bad: Mask = @bitCast((v -% @as(V, @splat(0x20))) > @as(V, @splat(0x5e)));
        if (bad != 0) return i + @ctz(bad);
    }
    while (i < s.len and s[i] >= 0x20 and s[i] < 0x7f) i += 1;
    return i;
}

pub const Parser = struct {
    gpa: std.mem.Allocator,
    state: State = .ground,
    params: [max_params]u16 = @splat(0),
    nparams: usize = 0,
    sub: u32 = 0,
    prefix: u8 = 0,
    inter: u8 = 0,
    overflow: bool = false,
    str: std.ArrayList(u8) = .empty,
    str_kind: Str = .osc,
    utf_cp: u32 = 0,
    utf_min: u32 = 0,
    utf_need: u8 = 0,

    const max_params = 32;
    const max_string = 64 << 20;
    const State = enum { ground, escape, csi, csi_ignore, string, string_esc };
    const Str = enum { osc, dcs, apc, ignore };

    pub fn deinit(p: *Parser) void {
        p.str.deinit(p.gpa);
    }

    pub fn feed(p: *Parser, h: anytype, bytes: []const u8) void {
        var i: usize = 0;
        while (i < bytes.len) {
            switch (p.state) {
                .ground => {
                    if (p.utf_need > 0) {
                        const b = bytes[i];
                        if (b & 0xc0 != 0x80) {
                            p.utf_need = 0;
                            h.print(0xfffd);
                            continue;
                        }
                        i += 1;
                        p.utf_cp = p.utf_cp << 6 | (b & 0x3f);
                        p.utf_need -= 1;
                        if (p.utf_need == 0) {
                            const cp = p.utf_cp;
                            const ok = cp >= p.utf_min and cp <= 0x10ffff and !(cp >= 0xd800 and cp < 0xe000);
                            h.print(if (ok) @intCast(cp) else 0xfffd);
                        }
                        continue;
                    }
                    const b = bytes[i];
                    if (b >= 0x20 and b < 0x7f) {
                        const n = asciiRun(bytes[i..]);
                        h.printAscii(bytes[i..][0..n]);
                        i += n;
                        if (i + 1 < bytes.len and bytes[i] == '\r' and bytes[i + 1] == '\n') {
                            i += 2;
                            if (comptime @hasDecl(@TypeOf(h.*), "crlf")) h.crlf() else {
                                h.execute('\r');
                                h.execute('\n');
                            }
                        }
                        continue;
                    }
                    if (b == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '[') {
                        var j = i + 2;
                        var prefix: u8 = 0;
                        if (j < bytes.len and bytes[j] >= '<' and bytes[j] <= '?') {
                            prefix = bytes[j];
                            j += 1;
                        }
                        var np: usize = 0;
                        var val: u16 = 0;
                        var in_num = false;
                        var fast_ok = true;
                        while (j < bytes.len) {
                            const cb = bytes[j];
                            if (cb >= '0' and cb <= '9') {
                                val = val *| 10 +| (cb - '0');
                                in_num = true;
                                j += 1;
                            } else if (cb == ';') {
                                if (np >= max_params) {
                                    fast_ok = false;
                                    break;
                                }
                                p.params[np] = val;
                                np += 1;
                                val = 0;
                                in_num = false;
                                j += 1;
                            } else if (cb >= 0x40 and cb <= 0x7e) {
                                if (in_num or np > 0) {
                                    if (np >= max_params) {
                                        fast_ok = false;
                                        break;
                                    }
                                    p.params[np] = val;
                                    np += 1;
                                }
                                i = j + 1;
                                h.csi(Csi{
                                    .params = p.params[0..np],
                                    .sub = 0,
                                    .prefix = prefix,
                                    .inter = 0,
                                    .final = cb,
                                });
                                fast_ok = false;
                                j = 0;
                                break;
                            } else {
                                fast_ok = false;
                                break;
                            }
                        }
                        if (j == 0 and !fast_ok) continue;
                        if (fast_ok) {
                            // Hit end-of-buffer mid-CSI: preserve state for next feed().
                            if (in_num and np < max_params) {
                                p.params[np] = val;
                                np += 1;
                            } else if (np == 0) {
                                p.params[0] = 0;
                            }
                            p.nparams = np;
                            p.sub = 0;
                            p.prefix = prefix;
                            p.inter = 0;
                            p.state = .csi;
                            i = bytes.len;
                            continue;
                        }
                    }
                    if (b >= 0xc2 and b <= 0xf4) {
                        var cps: [128]u21 = undefined;
                        var n: usize = 0;
                        while (n < cps.len and i < bytes.len) {
                            const c = bytes[i];
                            if (c >= 0x20 and c < 0x7f) {
                                cps[n] = c;
                                n += 1;
                                i += 1;
                            } else if (c >= 0xc2 and c <= 0xdf) {
                                if (i + 1 >= bytes.len) break;
                                const c1 = bytes[i + 1];
                                if (c1 & 0xc0 != 0x80) break;
                                cps[n] = (@as(u21, c & 0x1f) << 6) | (c1 & 0x3f);
                                n += 1;
                                i += 2;
                            } else if (c >= 0xe0 and c <= 0xef) {
                                if (i + 2 >= bytes.len) break;
                                const c1 = bytes[i + 1];
                                const c2 = bytes[i + 2];
                                if ((c1 & 0xc0 != 0x80) or (c2 & 0xc0 != 0x80)) break;
                                const cp: u21 = (@as(u21, c & 0x0f) << 12) | (@as(u21, c1 & 0x3f) << 6) | (c2 & 0x3f);
                                if (cp < 0x800 or (cp >= 0xd800 and cp < 0xe000)) break;
                                cps[n] = cp;
                                n += 1;
                                i += 3;
                            } else if (c >= 0xf0 and c <= 0xf4) {
                                if (i + 3 >= bytes.len) break;
                                const c1 = bytes[i + 1];
                                const c2 = bytes[i + 2];
                                const c3 = bytes[i + 3];
                                if ((c1 & 0xc0 != 0x80) or (c2 & 0xc0 != 0x80) or (c3 & 0xc0 != 0x80)) break;
                                const cp: u32 = (@as(u32, c & 0x07) << 18) | (@as(u32, c1 & 0x3f) << 12) | (@as(u32, c2 & 0x3f) << 6) | (c3 & 0x3f);
                                if (cp < 0x10000 or cp > 0x10ffff) break;
                                cps[n] = @intCast(cp);
                                n += 1;
                                i += 4;
                            } else break;
                        }
                        if (n > 0) {
                            if (@hasDecl(@TypeOf(h.*), "printRun")) {
                                h.printRun(cps[0..n]);
                            } else {
                                for (cps[0..n]) |cp| h.print(cp);
                            }
                            continue;
                        }
                    }
                    i += 1;
                    switch (b) {
                        0x1b => p.enterEscape(),
                        '\r' => {
                            if (i < bytes.len and bytes[i] == '\n') {
                                i += 1;
                                if (comptime @hasDecl(@TypeOf(h.*), "crlf")) h.crlf() else {
                                    h.execute('\r');
                                    h.execute('\n');
                                }
                            } else {
                                h.execute('\r');
                            }
                        },
                        0...0x0c, 0x0e...0x1a, 0x1c...0x1f => h.execute(b),
                        0xc2...0xdf => p.startUtf(b & 0x1f, 1, 0x80),
                        0xe0...0xef => p.startUtf(b & 0x0f, 2, 0x800),
                        0xf0...0xf4 => p.startUtf(b & 0x07, 3, 0x10000),
                        0x7f => {},
                        else => h.print(0xfffd),
                    }
                },
                .escape => {
                    const b = bytes[i];
                    i += 1;
                    switch (b) {
                        '[' => {
                            p.state = .csi;
                            p.params[0] = 0;
                            p.nparams = 0;
                            p.sub = 0;
                        },
                        ']' => p.enterString(.osc),
                        'P' => p.enterString(.dcs),
                        '_' => p.enterString(.apc),
                        '^', 'X' => p.enterString(.ignore),
                        0x20...0x2f => p.inter = b,
                        0x1b => p.enterEscape(),
                        0x18, 0x1a => p.state = .ground,
                        0...0x17, 0x19, 0x1c...0x1f => h.execute(b),
                        0x7f => {},
                        else => {
                            p.state = .ground;
                            if (b < 0x80) h.esc(p.inter, b);
                        },
                    }
                },
                .csi => {
                    while (i < bytes.len and p.state == .csi) {
                        const b = bytes[i];
                        i += 1;
                        p.csiByte(h, b);
                    }
                },
                .csi_ignore => {
                    const b = bytes[i];
                    i += 1;
                    p.csiByte(h, b);
                },
                .string => {
                    const rest = bytes[i..];
                    const end = std.mem.findAny(u8, rest, "\x1b\x07\x18\x1a") orelse rest.len;
                    p.collect(rest[0..end]);
                    i += end;
                    if (end == rest.len) continue;
                    i += 1;
                    switch (rest[end]) {
                        0x1b => p.state = .string_esc,
                        0x07 => if (p.str_kind == .osc) p.finishString(h) else p.collect("\x07"),
                        else => p.state = .ground,
                    }
                },
                .string_esc => {
                    // ESC always ends the string; a following '\' completes ST.
                    p.finishString(h);
                    if (bytes[i] == '\\') i += 1 else p.enterEscape();
                },
            }
        }
    }

    fn startUtf(p: *Parser, bits: u8, need: u8, min: u32) void {
        p.utf_cp = bits;
        p.utf_need = need;
        p.utf_min = min;
    }

    fn enterEscape(p: *Parser) void {
        p.state = .escape;
        p.prefix = 0;
        p.inter = 0;
    }

    fn enterString(p: *Parser, kind: Str) void {
        p.state = .string;
        p.str_kind = kind;
        p.overflow = false;
        p.str.clearRetainingCapacity();
    }

    fn collect(p: *Parser, s: []const u8) void {
        if (p.str_kind == .ignore or p.overflow) return;
        if (p.str.items.len + s.len > max_string) {
            p.overflow = true;
            return;
        }
        p.str.appendSlice(p.gpa, s) catch {
            p.overflow = true;
        };
    }

    fn finishString(p: *Parser, h: anytype) void {
        p.state = .ground;
        if (!p.overflow) switch (p.str_kind) {
            .osc => h.osc(p.str.items),
            .dcs => h.dcs(p.str.items),
            .apc => h.apc(p.str.items),
            .ignore => {},
        };
        if (p.str.capacity > 1 << 20) p.str.clearAndFree(p.gpa);
    }

    fn csiByte(p: *Parser, h: anytype, b: u8) void {
        switch (b) {
            '0'...'9' => {
                if (p.nparams == 0) p.nparams = 1;
                const v = &p.params[p.nparams - 1];
                v.* = v.* *| 10 +| (b - '0');
            },
            ';', ':' => {
                if (p.nparams == 0) p.nparams = 1;
                if (p.nparams == max_params) {
                    p.state = .csi_ignore;
                    return;
                }
                p.params[p.nparams] = 0;
                if (b == ':') p.sub |= @as(u32, 1) << @intCast(p.nparams);
                p.nparams += 1;
            },
            '<'...'?' => if (p.nparams == 0 and p.prefix == 0) {
                p.prefix = b;
            } else {
                p.state = .csi_ignore;
            },
            0x20...0x2f => p.inter = b,
            0x40...0x7e => {
                const run = p.state == .csi;
                p.state = .ground;
                if (run) h.csi(Csi{
                    .params = p.params[0..p.nparams],
                    .sub = p.sub,
                    .prefix = p.prefix,
                    .inter = p.inter,
                    .final = b,
                });
            },
            0x1b => p.enterEscape(),
            0x18, 0x1a => p.state = .ground,
            0...0x17, 0x19, 0x1c...0x1f => h.execute(b),
            0x7f => {},
            else => p.state = .ground,
        }
    }
};