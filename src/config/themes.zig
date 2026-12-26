//! Built-in and user-installed color themes (`~/.config/zterm/themes/*.toml`).
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const root = @import("root.zig");
const validate = @import("validate.zig");
const palette = core.palette;
const toml = core.toml;

const windows = builtin.os.tag == .windows;
const Allocator = std.mem.Allocator;
const Rgb = palette.Rgb;
const hex = palette.hex;

pub const ThemeEntry = struct {
    name: []const u8,
    is_dark: bool,
    palette: palette.Palette,
    builtin: bool = true,
};

pub fn isValidThemeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (name[0] == '.') return false;
    if (std.mem.find(u8, name, "..") != null) return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '-' or ch == '_' or ch == '.';
        if (!ok) return false;
    }
    return true;
}

/// Directory storing user-installed themes (`%APPDATA%\zterm\themes` or `$XDG_CONFIG_HOME/zterm/themes`).
pub fn themesDir(arena: Allocator, sys: root.System) ![]const u8 {
    if (windows) {
        const base = sys.env.get("APPDATA") orelse ".";
        return std.mem.concat(arena, u8, &.{ base, "\\zterm\\themes" });
    }
    const base = sys.env.get("XDG_CONFIG_HOME") orelse try std.mem.concat(arena, u8, &.{ sys.env.get("HOME") orelse ".", "/.config" });
    return std.mem.concat(arena, u8, &.{ base, "/zterm/themes" });
}

fn makePalette(
    is_dark: bool,
    bg: u24,
    fg: u24,
    cursor: ?u24,
    sel_fg: ?u24,
    sel_bg: ?u24,
    base: [16]u24,
    tab_bg: u24,
    tab_inactive: u24,
    accent: u24,
    sep: u24,
    ui_bg: u24,
    ui_prompt: u24,
    ui_sel_bg: u24,
    ui_sel_fg: u24,
    ui_dim: u24,
    search_match_fg: u24,
    search_match_bg: u24,
    search_focus_fg: u24,
    search_focus_bg: u24,
) palette.Palette {
    var t: [256]Rgb = (palette.Palette{}).table;
    for (base, 0..) |c, i| t[i] = hex(c);
    _ = is_dark;
    return .{
        .table = t,
        .fg = hex(fg),
        .bg = hex(bg),
        .cursor = if (cursor) |c| hex(c) else null,
        .selection = .{
            .fg = if (sel_fg) |c| hex(c) else null,
            .bg = if (sel_bg) |c| hex(c) else null,
        },
        .search = .{
            .match_fg = hex(search_match_fg),
            .match_bg = hex(search_match_bg),
            .focused_fg = hex(search_focus_fg),
            .focused_bg = hex(search_focus_bg),
        },
        .tabs = .{
            .bg = hex(tab_bg),
            .active_bg = null,
            .active_fg = null,
            .inactive_fg = hex(tab_inactive),
            .accent = hex(accent),
            .separator = hex(sep),
        },
        .pane = .{
            .active_border = hex(accent),
            .inactive_border = hex(sep),
        },
        .palette_ui = .{
            .bg = hex(ui_bg),
            .border = hex(accent),
            .title = hex(base[3]),
            .prompt_bg = hex(ui_prompt),
            .fg = hex(fg),
            .selected_bg = hex(ui_sel_bg),
            .selected_fg = hex(ui_sel_fg),
            .dim_fg = hex(ui_dim),
        },
    };
}

pub const builtins = [_]ThemeEntry{
    .{
        .name = "zterm-dark",
        .is_dark = true,
        .palette = .{},
    },
    .{
        .name = "zterm-light",
        .is_dark = false,
        .palette = palette.lightDefault(),
    },
    .{
        .name = "foot",
        .is_dark = true,
        .palette = makePalette(
            true,
            0x242424,
            0xffffff,
            0xffffff,
            0xffffff,
            0x008000,
            .{
                0x242424, 0xf62b5a, 0x47b413, 0xe3c401, 0x24acd4, 0xf2affd, 0x13c299, 0xe6e6e6,
                0x616161, 0xff4d51, 0x35d450, 0xe9e836, 0x5dc5f8, 0xfeabf2, 0x24dfc4, 0xffffff,
            },
            0x1c1c1c,
            0x9e9e9e,
            0x24acd4,
            0x3f3f3f,
            0x2b2b2b,
            0x1a1a1a,
            0x008000,
            0xffffff,
            0x9e9e9e,
            0x242424,
            0xe3c401,
            0x242424,
            0x35d450,
        ),
    },
    .{
        .name = "catppuccin-mocha",
        .is_dark = true,
        .palette = makePalette(
            true,
            0x1e1e2e,
            0xcdd6f4,
            0xf5e0dc,
            0x1e1e2e,
            0xf5e0dc,
            .{
                0x45475a, 0xf38ba8, 0xa6e3a1, 0xf9e2af, 0x89b4fa, 0xf5c2e7, 0x94e2d5, 0xbac2de,
                0x585b70, 0xf38ba8, 0xa6e3a1, 0xf9e2af, 0x89b4fa, 0xf5c2e7, 0x94e2d5, 0xa6adc8,
            },
            0x181825,
            0x7f849c,
            0x89b4fa,
            0x313244,
            0x181825,
            0x11111b,
            0x313244,
            0xcdd6f4,
            0x7f849c,
            0x1e1e2e,
            0xf9e2af,
            0x1e1e2e,
            0xfab387,
        ),
    },
    .{
        .name = "catppuccin-latte",
        .is_dark = false,
        .palette = makePalette(
            false,
            0xeff1f5,
            0x4c4f69,
            0xdc8a78,
            0xeff1f5,
            0xdc8a78,
            .{
                0x5c5f77, 0xd20f39, 0x40a02b, 0xdf8e1d, 0x1e66f5, 0xea76cb, 0x179299, 0xacb0be,
                0x6c6f85, 0xd20f39, 0x40a02b, 0xdf8e1d, 0x1e66f5, 0xea76cb, 0x179299, 0xbcc0cc,
            },
            0xe6e9ef,
            0x7c7f93,
            0x1e66f5,
            0xccd0da,
            0xe6e9ef,
            0xdce0e8,
            0xccd0da,
            0x4c4f69,
            0x7c7f93,
            0x4c4f69,
            0xf9e2af,
            0xeff1f5,
            0xdf8e1d,
        ),
    },
    .{
        .name = "gruvbox-dark",
        .is_dark = true,
        .palette = makePalette(
            true,
            0x282828,
            0xebdbb2,
            0xebdbb2,
            0x282828,
            0xd79921,
            .{
                0x282828, 0xcc241d, 0x98971a, 0xd79921, 0x458588, 0xb16286, 0x689d6a, 0xa89984,
                0x928374, 0xfb4934, 0xb8bb26, 0xfabd2f, 0x83a598, 0xd3869b, 0x8ec07c, 0xebdbb2,
            },
            0x1d2021,
            0x928374,
            0xd79921,
            0x504945,
            0x1d2021,
            0x141617,
            0x3c3836,
            0xfbf1c7,
            0x928374,
            0x282828,
            0xfabd2f,
            0x282828,
            0xfe8019,
        ),
    },
    .{
        .name = "nord",
        .is_dark = true,
        .palette = makePalette(
            true,
            0x2e3440,
            0xd8dee9,
            0xd8dee9,
            0x2e3440,
            0x88c0d0,
            .{
                0x3b4252, 0xbf616a, 0xa3be8c, 0xebcb8b, 0x81a1c1, 0xb48ead, 0x88c0d0, 0xe5e9f0,
                0x4c566a, 0xbf616a, 0xa3be8c, 0xebcb8b, 0x81a1c1, 0xb48ead, 0x8fbcbb, 0xeceff4,
            },
            0x242933,
            0x7b88a1,
            0x88c0d0,
            0x434c5e,
            0x242933,
            0x1d222b,
            0x3b4252,
            0xeceff4,
            0x7b88a1,
            0x2e3440,
            0xebcb8b,
            0x2e3440,
            0xd08770,
        ),
    },
    .{
        .name = "tokyo-night",
        .is_dark = true,
        .palette = makePalette(
            true,
            0x1a1b26,
            0xc0caf5,
            0xc0caf5,
            0xc0caf5,
            0x33467c,
            .{
                0x15161e, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xa9b1d6,
                0x414868, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xc0caf5,
            },
            0x16161e,
            0x565f89,
            0x7aa2f7,
            0x292e42,
            0x16161e,
            0x101014,
            0x292e42,
            0xc0caf5,
            0x565f89,
            0x1a1b26,
            0xe0af68,
            0x1a1b26,
            0xff9e64,
        ),
    },
    .{
        .name = "dracula",
        .is_dark = true,
        .palette = makePalette(
            true,
            0x282a36,
            0xf8f8f2,
            0xf8f8f2,
            0xf8f8f2,
            0x44475a,
            .{
                0x21222c, 0xff5555, 0x50fa7b, 0xf1fa8c, 0xbd93f9, 0xff79c6, 0x8be9fd, 0xf8f8f2,
                0x6272a4, 0xff6e6e, 0x69ff94, 0xffffa5, 0xd6acff, 0xff92df, 0xa4ffff, 0xffffff,
            },
            0x21222c,
            0x6272a4,
            0xbd93f9,
            0x44475a,
            0x21222c,
            0x191a21,
            0x44475a,
            0xf8f8f2,
            0x6272a4,
            0x282a36,
            0xf1fa8c,
            0x282a36,
            0xffb86c,
        ),
    },
    .{
        .name = "solarized-light",
        .is_dark = false,
        .palette = makePalette(
            false,
            0xfdf6e3,
            0x657b83,
            0x657b83,
            0xfdf6e3,
            0x268bd2,
            .{
                0x073642, 0xdc322f, 0x859900, 0xb58900, 0x268bd2, 0xd33682, 0x2aa198, 0xeee8d5,
                0x002b36, 0xcb4b16, 0x586e75, 0x657b83, 0x839496, 0x6c71c4, 0x93a1a1, 0xfdf6e3,
            },
            0xeee8d5,
            0x93a1a1,
            0x268bd2,
            0xd5cdb6,
            0xeee8d5,
            0xfdf6e3,
            0xd5cdb6,
            0x073642,
            0x839496,
            0x073642,
            0xeee8d5,
            0xfdf6e3,
            0xcb4b16,
        ),
    },
};

pub fn builtinByName(name: []const u8) ?ThemeEntry {
    for (builtins) |t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

fn isDarkRgb(c: Rgb) bool {
    const lum: u32 = @as(u32, c.r) * 299 + @as(u32, c.g) * 587 + @as(u32, c.b) * 114;
    return lum < 128_000;
}

fn parseThemeToml(v: toml.Value, name: []const u8) ThemeEntry {
    const colors_tbl = v.get("colors");
    const has_colors = colors_tbl != null;
    const prefix: []const u8 = if (has_colors) "colors" else "";
    const scope: toml.Value = if (colors_tbl) |ct| ct else v;

    var is_dark: bool = true;
    if (scope.str("theme")) |ts| {
        if (std.mem.eql(u8, ts, "light")) {
            is_dark = false;
        } else if (std.mem.eql(u8, ts, "dark")) {
            is_dark = true;
        }
    } else if (scope.str("primary.background")) |bg_s| {
        if (root.parseColor(bg_s)) |bg| {
            is_dark = isDarkRgb(bg);
        }
    }

    var p: palette.Palette = if (is_dark) .{} else palette.lightDefault();
    if (has_colors) {
        root.parsePalette(v, prefix, &p);
    } else {
        // Bare top-level color tables: synthesize a wrapper table? Just call parsePalette on root
        // via helper on scope itself.
        root.parsePaletteValue(scope, &p);
    }
    return .{
        .name = name,
        .is_dark = is_dark,
        .palette = p,
        .builtin = false,
    };
}

pub fn loadThemeFile(arena: Allocator, sys: root.System, path: []const u8, name: []const u8) !ThemeEntry {
    if (!isValidThemeName(name)) return error.InvalidThemeName;
    const text = try std.Io.Dir.cwd().readFileAlloc(sys.io, path, arena, .limited(4 << 20));
    var parser: toml.Parser = .{ .arena = arena, .s = text, .file = path };
    const tree = try parser.parse();
    return parseThemeToml(tree, name);
}

fn themeFilePath(arena: Allocator, sys: root.System, name: []const u8) ![]const u8 {
    const dir = try themesDir(arena, sys);
    const sep = if (windows) "\\" else "/";
    return std.mem.concat(arena, u8, &.{ dir, sep, name, ".toml" });
}

/// Resolves a theme by name: user-installed `<themesDir>/<name>.toml` overrides built-ins.
pub fn resolveTheme(arena: Allocator, sys: root.System, name: []const u8) ?ThemeEntry {
    if (!isValidThemeName(name)) return null;
    if (themeFilePath(arena, sys, name)) |path| {
        if (loadThemeFile(arena, sys, path, name)) |entry| {
            return entry;
        } else |_| {}
    } else |_| {}
    return builtinByName(name);
}

/// Lists all built-in and user-installed themes, sorted by name (user themes override built-ins).
pub fn listThemes(arena: Allocator, sys: root.System) ![]const ThemeEntry {
    var out: std.ArrayList(ThemeEntry) = .empty;
    for (builtins) |b| try out.append(arena, b);

    const dir_path = try themesDir(arena, sys);
    if (std.Io.Dir.cwd().openDir(sys.io, dir_path, .{ .iterate = true })) |d_const| {
        var d = d_const;
        defer d.close(sys.io);
        var it = d.iterate();
        while (try it.next(sys.io)) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link and entry.kind != .unknown) continue;
            if (!std.mem.endsWith(u8, entry.name, ".toml")) continue;
            const stem = entry.name[0 .. entry.name.len - 5];
            if (!isValidThemeName(stem)) continue;
            const full = try std.mem.concat(arena, u8, &.{ dir_path, if (windows) "\\" else "/", entry.name });
            const tname = try arena.dupe(u8, stem);
            const loaded = loadThemeFile(arena, sys, full, tname) catch continue;
            var replaced = false;
            for (out.items) |*item| {
                if (std.mem.eql(u8, item.name, tname)) {
                    item.* = loaded;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) try out.append(arena, loaded);
        }
    } else |_| {}

    std.mem.sort(ThemeEntry, out.items, {}, struct {
        fn lt(_: void, a: ThemeEntry, b: ThemeEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    return out.items;
}

pub const InstallError = error{
    InvalidThemeName,
    InvalidTheme,
} || std.mem.Allocator.Error || std.Io.File.OpenError || std.Io.File.ReadError || std.Io.File.WriteError || std.Io.Dir.CreateDirPathError || error{ ReadFailed, WriteFailed, FileTooBig };

/// Validates `src_path` as TOML config and installs it into `<themesDir>/<name>.toml`.
/// When `report_out` is non-null and validation fails, it is populated with diagnostics.
pub fn installTheme(
    gpa: Allocator,
    arena: Allocator,
    sys: root.System,
    src_path: []const u8,
    name_override: ?[]const u8,
    report_out: ?*validate.Report,
) ![]const u8 {
    const raw_name = name_override orelse blk: {
        const base = std.fs.path.basename(src_path);
        break :blk if (std.mem.endsWith(u8, base, ".toml")) base[0 .. base.len - 5] else base;
    };
    if (!isValidThemeName(raw_name)) return error.InvalidThemeName;

    const text = try std.Io.Dir.cwd().readFileAlloc(sys.io, src_path, arena, .limited(4 << 20));
    var rep = try validate.checkTomlString(gpa, src_path, text);
    if (!rep.ok()) {
        if (report_out) |out| {
            out.* = rep;
        } else {
            rep.deinit(gpa);
        }
        return error.InvalidTheme;
    }
    rep.deinit(gpa);

    const dir = try themesDir(arena, sys);
    try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    const dst = try themeFilePath(arena, sys, raw_name);
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = dst, .data = text });
    return dst;
}

pub fn removeTheme(arena: Allocator, sys: root.System, name: []const u8) ![]const u8 {
    if (!isValidThemeName(name)) return error.InvalidThemeName;
    const dst = try themeFilePath(arena, sys, name);
    try std.Io.Dir.cwd().deleteFile(sys.io, dst);
    return dst;
}

test "isValidThemeName and built-in themes" {
    try std.testing.expect(isValidThemeName("catppuccin-mocha"));
    try std.testing.expect(isValidThemeName("my_theme.v1"));
    try std.testing.expect(!isValidThemeName(""));
    try std.testing.expect(!isValidThemeName(".hidden"));
    try std.testing.expect(!isValidThemeName("a..b"));
    try std.testing.expect(!isValidThemeName("a/b"));
    try std.testing.expect(!isValidThemeName("bad name"));

    try std.testing.expectEqual(@as(usize, 10), builtins.len);
    const foot = builtinByName("foot").?;
    try std.testing.expect(foot.is_dark);
    try std.testing.expectEqual(hex(0x242424), foot.palette.bg);
    try std.testing.expectEqual(hex(0x008000), foot.palette.selection.bg.?);
    try std.testing.expect(!builtinByName("catppuccin-latte").?.is_dark);
    try std.testing.expect(!builtinByName("solarized-light").?.is_dark);
    try std.testing.expect(builtinByName("tokyo-night").?.is_dark);
}

test "installTheme, listThemes, resolveTheme, and removeTheme" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(arena);
    try env.put("XDG_CONFIG_HOME", base);
    try env.put("APPDATA", base);
    const sys: root.System = .{ .io = std.testing.io, .env = &env };

    // Valid theme install.
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "emerald.toml",
        .data =
        \\[colors.primary]
        \\background = "#0a2a1a"
        \\foreground = "#e0ffe8"
        \\
        ,
    });
    const src = try std.fmt.allocPrint(arena, "{s}/emerald.toml", .{base});
    const dst = try installTheme(gpa, arena, sys, src, null, null);
    try std.testing.expect(std.mem.endsWith(u8, dst, "emerald.toml"));

    // Resolve and list.
    const t = resolveTheme(arena, sys, "emerald").?;
    try std.testing.expect(!t.builtin);
    try std.testing.expect(t.is_dark);
    try std.testing.expectEqual(hex(0x0a2a1a), t.palette.bg);
    const all = try listThemes(arena, sys);
    try std.testing.expectEqual(@as(usize, builtins.len + 1), all.len);

    // Invalid theme fails validation and populates report.
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "bad.toml",
        .data = "[colors.primary]\nbackground = \"nope\"\n",
    });
    const bad_src = try std.fmt.allocPrint(arena, "{s}/bad.toml", .{base});
    var rep: validate.Report = .{};
    defer rep.deinit(gpa);
    try std.testing.expectError(error.InvalidTheme, installTheme(gpa, arena, sys, bad_src, "bad", &rep));
    try std.testing.expect(!rep.ok());

    // Remove installed theme.
    _ = try removeTheme(arena, sys, "emerald");
    try std.testing.expect(resolveTheme(arena, sys, "emerald") == null);
}
