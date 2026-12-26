//! 256-colour palette plus the dynamic foreground, background and cursor colours.
const std = @import("std");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub fn hex(v: u24) Rgb {
    return .{ .r = @intCast(v >> 16), .g = @intCast(v >> 8 & 0xff), .b = @intCast(v & 0xff) };
}

pub const SelectionColors = struct {
    /// null: invert the cell's foreground/background when both are null.
    fg: ?Rgb = null,
    bg: ?Rgb = null,
};

pub const SearchColors = struct {
    match_fg: Rgb = hex(0xffffff),
    match_bg: Rgb = hex(0x665500),
    focused_fg: Rgb = hex(0x000000),
    focused_bg: Rgb = hex(0xffa500),
};

pub const TabColors = struct {
    bg: Rgb = hex(0x202020),
    /// null: fall back to Palette.bg / Palette.fg.
    active_bg: ?Rgb = null,
    active_fg: ?Rgb = null,
    inactive_fg: Rgb = hex(0x9a9a9a),
    accent: Rgb = hex(0x6a9fb5),
    separator: Rgb = hex(0x3a3a3a),
};

pub const PaneColors = struct {
    active_border: Rgb = hex(0x6a9fb5),
    inactive_border: Rgb = hex(0x3a3a3a),
};

pub const PaletteUiColors = struct {
    bg: Rgb = hex(0x1f2229),
    border: Rgb = hex(0x6a9fb5),
    title: Rgb = hex(0xf4bf75),
    prompt_bg: Rgb = hex(0x14171d),
    fg: Rgb = hex(0xd8d8d8),
    selected_bg: Rgb = hex(0x364964),
    selected_fg: Rgb = hex(0xffffff),
    dim_fg: Rgb = hex(0x9aa5b1),
};

pub const Palette = struct {
    table: [256]Rgb = default_table,
    fg: Rgb = hex(0xd8d8d8),
    bg: Rgb = hex(0x181818),
    /// null: the cursor inverts the cell below it.
    cursor: ?Rgb = null,
    /// null: falls back to the cell background under a block cursor.
    cursor_text: ?Rgb = null,
    /// null: falls back to `cursor`, then default green.
    vi_cursor: ?Rgb = null,
    /// null: falls back to `bg`.
    vi_cursor_text: ?Rgb = null,
    /// Custom dim ANSI 0..7 colors; null dims the normal color by 2/3.
    dim: [8]?Rgb = @splat(null),
    selection: SelectionColors = .{},
    search: SearchColors = .{},
    tabs: TabColors = .{},
    pane: PaneColors = .{},
    palette_ui: PaletteUiColors = .{},
};

pub fn lightDefault() Palette {
    var t = default_table;
    const base = [16]u24{
        0xeff1f5, 0xd20f39, 0x40a02b, 0xdf8e1d, 0x1e66f5, 0x8839ef, 0x179299, 0x4c4f69,
        0x9ca0b0, 0xe64553, 0x3a9126, 0xc7770d, 0x2a6ff7, 0x994ff2, 0x0f8087, 0x1e1e2e,
    };
    for (base, 0..) |c, i| t[i] = hex(c);
    return .{
        .table = t,
        .fg = hex(0x1e1e2e),
        .bg = hex(0xf7f7f7),
        .cursor = hex(0x1e66f5),
        .selection = .{},
        .search = .{
            .match_fg = hex(0x1e1e2e),
            .match_bg = hex(0xf9e2af),
            .focused_fg = hex(0xffffff),
            .focused_bg = hex(0xdf8e1d),
        },
        .tabs = .{
            .bg = hex(0xe6e8ef),
            .active_bg = null,
            .active_fg = null,
            .inactive_fg = hex(0x6c6f85),
            .accent = hex(0x1e66f5),
            .separator = hex(0xccd0da),
        },
        .pane = .{
            .active_border = hex(0x1e66f5),
            .inactive_border = hex(0xccd0da),
        },
        .palette_ui = .{
            .bg = hex(0xeff1f5),
            .border = hex(0x1e66f5),
            .title = hex(0xdf8e1d),
            .prompt_bg = hex(0xffffff),
            .fg = hex(0x1e1e2e),
            .selected_bg = hex(0xcfe0ff),
            .selected_fg = hex(0x1e1e2e),
            .dim_fg = hex(0x6c6f85),
        },
    };
}

const default_table: [256]Rgb = blk: {
    var t: [256]Rgb = undefined;
    const base = [16]u24{
        0x181818, 0xac4242, 0x90a959, 0xf4bf75, 0x6a9fb5, 0xaa759f, 0x75b5aa, 0xd8d8d8,
        0x6b6b6b, 0xc55555, 0xaac474, 0xfeca88, 0x82b8c8, 0xc28cb8, 0x93d3c3, 0xf8f8f8,
    };
    for (base, 0..) |c, i| t[i] = hex(c);
    const level = [6]u8{ 0, 95, 135, 175, 215, 255 };
    for (0..216) |i| t[16 + i] = .{ .r = level[i / 36], .g = level[i / 6 % 6], .b = level[i % 6] };
    for (0..24) |i| {
        const v: u8 = @intCast(8 + i * 10);
        t[232 + i] = .{ .r = v, .g = v, .b = v };
    }
    break :blk t;
};

fn channel(s: []const u8) ?u8 {
    if (s.len == 0 or s.len > 4) return null;
    const v: u32 = std.fmt.parseInt(u16, s, 16) catch return null;
    const max = (@as(u32, 1) << @intCast(s.len * 4)) - 1;
    return @intCast((v * 255 + max / 2) / max);
}

/// Parses the X11 forms `rgb:r/g/b` (1-4 digits each) and `#rgb`, `#rrggbb`, ...
pub fn parse(s: []const u8) ?Rgb {
    if (std.mem.startsWith(u8, s, "rgb:")) {
        var it = std.mem.splitScalar(u8, s[4..], '/');
        const r = channel(it.next() orelse return null) orelse return null;
        const g = channel(it.next() orelse return null) orelse return null;
        const b = channel(it.next() orelse return null) orelse return null;
        return if (it.next() == null) .{ .r = r, .g = g, .b = b } else null;
    }
    if (s.len < 4 or s[0] != '#' or (s.len - 1) % 3 != 0) return null;
    const n = (s.len - 1) / 3;
    return .{
        .r = channel(s[1..][0..n]) orelse return null,
        .g = channel(s[1 + n ..][0..n]) orelse return null,
        .b = channel(s[1 + 2 * n ..][0..n]) orelse return null,
    };
}