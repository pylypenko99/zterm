#!/usr/bin/env python3
"""Generate multi-resolution extra/zterm.ico from the exact vector geometry of extra/zterm.svg."""
import math
import pathlib
import struct
import zlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "extra" / "zterm.ico"


def sd_rounded_box(px, py, cx, cy, hw, hh, r):
    dx = abs(px - cx) - hw + r
    dy = abs(py - cy) - hh + r
    outside = math.hypot(max(dx, 0.0), max(dy, 0.0))
    inside = min(max(dx, dy), 0.0)
    return outside + inside - r


def sd_segment(px, py, ax, ay, bx, by):
    vx, vy = bx - ax, by - ay
    wx, wy = px - ax, py - ay
    denom = vx * vx + vy * vy
    t = 0.0 if denom == 0.0 else max(0.0, min(1.0, (wx * vx + wy * vy) / denom))
    return math.hypot(px - (ax + t * vx), py - (ay + t * vy))


def blend(dst, r, g, b, a):
    a = max(0.0, min(1.0, a))
    if a <= 0.0:
        return dst
    dr, dg, db, da = dst
    oa = a + da * (1.0 - a)
    if oa <= 0.0:
        return (0.0, 0.0, 0.0, 0.0)
    return (
        (r * a + dr * da * (1.0 - a)) / oa,
        (g * a + dg * da * (1.0 - a)) / oa,
        (b * a + db * da * (1.0 - a)) / oa,
        oa,
    )


def hex_rgb(s):
    s = s.lstrip("#")
    return (int(s[0:2], 16) / 255.0, int(s[2:4], 16) / 255.0, int(s[4:6], 16) / 255.0)


BG = hex_rgb("#181825")
BORDER = hex_rgb("#313244")
BLUE = hex_rgb("#89b4fa")
GREEN = hex_rgb("#a6e3a1")


def sample(x, y):
    # SVG viewBox 0 0 64 64
    px = (0.0, 0.0, 0.0, 0.0)
    # <rect x="4" y="8" width="56" height="48" rx="10" ry="10" fill="#181825" stroke="#313244" stroke-width="2.5"/>
    d_box = sd_rounded_box(x, y, 32.0, 32.0, 28.0, 24.0, 10.0)
    if d_box <= 0.0:
        px = blend(px, BG[0], BG[1], BG[2], 1.0)
    if abs(d_box) <= 1.25:
        px = blend(px, BORDER[0], BORDER[1], BORDER[2], 1.0)

    # Chevron: M16 23 L27 32 L16 41, stroke #89b4fa, width 4.5, round caps
    d_chev = min(
        sd_segment(x, y, 16.0, 23.0, 27.0, 32.0),
        sd_segment(x, y, 27.0, 32.0, 16.0, 41.0),
    )
    if d_chev <= 2.25:
        px = blend(px, BLUE[0], BLUE[1], BLUE[2], 1.0)

    # Underline bar: (31,41)-(46,41), stroke #a6e3a1, width 4.5, round caps
    if sd_segment(x, y, 31.0, 41.0, 46.0, 41.0) <= 2.25:
        px = blend(px, GREEN[0], GREEN[1], GREEN[2], 1.0)

    # Translucent Z: M35 20 H47 L35 32 H47, stroke #89b4fa, width 3, opacity 0.7
    d_z = min(
        sd_segment(x, y, 35.0, 20.0, 47.0, 20.0),
        sd_segment(x, y, 47.0, 20.0, 35.0, 32.0),
        sd_segment(x, y, 35.0, 32.0, 47.0, 32.0),
    )
    if d_z <= 1.5:
        px = blend(px, BLUE[0], BLUE[1], BLUE[2], 0.7)

    return px


def render_png(size):
    ss = 4 if size <= 48 else 2
    inv_ss2 = 1.0 / (ss * ss)
    rows = bytearray()
    for y in range(size):
        rows.append(0)  # PNG filter type None
        for x in range(size):
            ar = ag = ab = aa = 0.0
            for sy in range(ss):
                for sx in range(ss):
                    u = (x + (sx + 0.5) / ss) * (64.0 / size)
                    v = (y + (sy + 0.5) / ss) * (64.0 / size)
                    r, g, b, a = sample(u, v)
                    # Accumulate premultiplied for correct filtering
                    ar += r * a
                    ag += g * a
                    ab += b * a
                    aa += a
            aa *= inv_ss2
            if aa > 0.0:
                r = min(1.0, max(0.0, (ar * inv_ss2) / aa))
                g = min(1.0, max(0.0, (ag * inv_ss2) / aa))
                b = min(1.0, max(0.0, (ab * inv_ss2) / aa))
            else:
                r = g = b = 0.0
            rows.extend((
                int(round(r * 255.0)),
                int(round(g * 255.0)),
                int(round(b * 255.0)),
                int(round(min(1.0, aa) * 255.0)),
            ))

    def chunk(tag, data):
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    idat = zlib.compress(bytes(rows), 9)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def main():
    sizes = [16, 32, 48, 256]
    pngs = [(s, render_png(s)) for s in sizes]
    header = struct.pack("<HHH", 0, 1, len(pngs))
    offset = 6 + 16 * len(pngs)
    entries = bytearray()
    payload = bytearray()
    for s, data in pngs:
        bsize = 0 if s == 256 else s
        entries.extend(struct.pack("<BBBBHHII", bsize, bsize, 0, 0, 1, 32, len(data), offset))
        payload.extend(data)
        offset += len(data)
    OUT.write_bytes(header + bytes(entries) + bytes(payload))
    print(f"Wrote {OUT} ({OUT.stat().st_size} bytes, sizes={sizes})")


if __name__ == "__main__":
    main()
