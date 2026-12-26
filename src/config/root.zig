//! Loads alacritty.toml into the settings zterm understands.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const input = @import("input");
const toml = core.toml;
const palette = core.palette;

const windows = builtin.os.tag == .windows;
const Allocator = std.mem.Allocator;

pub const Config = struct {
    font_family: []const u8 = if (windows) "Consolas" else "monospace",
    /// Points.
    font_size: f32 = 11.25,
    cols: usize = 80,
    lines: usize = 24,
    pad_x: i32 = 0,
    pad_y: i32 = 0,
    dynamic_padding: bool = false,
    title: []const u8 = "zterm",
    dynamic_title: bool = true,
    start_maximized: bool = false,
    start_fullscreen: bool = false,
    history: usize = 10_000,
    scroll_multiplier: i32 = 3,
    cursor: core.terminal.CursorStyle = .{},
    blink_interval: u32 = 750,
    unfocused_hollow: bool = true,
    copy_on_select: bool = false,
    separators: []const u8 = core.selection.default_separators,
    colors: palette.Palette = .{},
    shell: []const []const u8 = &.{if (windows) "powershell.exe" else "/bin/sh"},
    cwd: ?[]const u8 = null,
    live_reload: bool = true,
    env: []const [2][]const u8 = &.{},
    /// Earlier entries win.
    bindings: []const input.Binding = &input.default_bindings,
    mouse_bindings: []const input.MouseBinding = &.{},

    pub fn action(cfg: *const Config, key: input.Key, mods: input.Mods, mode: input.ModeMask) ?input.Action {
        for (cfg.bindings) |b| if (b.key == key and b.mods == mods and b.mode.matches(mode)) return b.action;
        return null;
    }

    pub fn mouseAction(cfg: *const Config, button: input.MouseButton, mods: input.Mods, mode: input.ModeMask) ?input.Action {
        for (cfg.mouse_bindings) |b| if (b.button == button and b.mods == mods and b.mode.matches(mode)) return b.action;
        return null;
    }
};

/// What loading needs from the system.
pub const System = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
};

/// Path of the configuration file, whether or not it exists.
pub fn defaultPath(arena: Allocator, sys: System) ![]const u8 {
    if (windows) {
        return std.mem.concat(arena, u8, &.{ sys.env.get("APPDATA") orelse ".", "\\alacritty\\alacritty.toml" });
    }
    if (sys.env.get("XDG_CONFIG_HOME")) |d| return std.mem.concat(arena, u8, &.{ d, "/alacritty/alacritty.toml" });
    return std.mem.concat(arena, u8, &.{ sys.env.get("HOME") orelse ".", "/.config/alacritty/alacritty.toml" });
}

/// Last write time, null if the file does not exist.
pub fn modified(sys: System, path: []const u8) ?i96 {
    const s = std.Io.Dir.cwd().statFile(sys.io, path, .{}) catch return null;
    return s.mtime.nanoseconds;
}
fn loadTree(arena: Allocator, sys: System, path: []const u8, depth: u8) anyerror!toml.Value {
    const text = try std.Io.Dir.cwd().readFileAlloc(sys.io, path, arena, .limited(16 << 20));
    var p: toml.Parser = .{ .arena = arena, .s = text };
    const own = p.parse() catch |e| {
        std.log.err("{s}:{d}: {t}", .{ path, p.line(), e });
        return e;
    };
    const imports = if (own.get("general.import") != null) own.list("general.import") else own.list("import");
    if (imports.len == 0 or depth == 5) return own;
    const table = try arena.create(toml.Table);
    table.* = .empty;
    const merged: toml.Value = .{ .table = table };
    for (imports) |i| if (i == .string) {
        const s = i.string;
        const home = sys.env.get(if (windows) "USERPROFILE" else "HOME") orelse ".";
        const full = if (std.mem.startsWith(u8, s, "~/"))
            try std.mem.concat(arena, u8, &.{ home, "/", s[2..] })
        else if (std.fs.path.isAbsolute(s))
            s
        else
            try std.mem.concat(arena, u8, &.{ std.fs.path.dirname(path) orelse ".", "/", s });
        // Missing imports are skipped, as in Alacritty.
        const sub = loadTree(arena, sys, full, depth + 1) catch continue;
        try merged.merge(arena, sub);
    };
    try merged.merge(arena, own);
    return merged;
}

/// All memory comes from `arena` and lives as long as the returned configuration.
pub fn load(arena: Allocator, sys: System, path: []const u8) !Config {
    return fromToml(arena, try loadTree(arena, sys, path, 0));
}
fn color(v: toml.Value, path: []const u8) ?palette.Rgb {
    const s = v.str(path) orelse return null;
    if (std.mem.startsWith(u8, s, "0x") and s.len == 8) {
        return palette.hex(std.fmt.parseInt(u24, s[2..], 16) catch return null);
    }
    return palette.parse(s);
}

/// Number at `path` limited to min..max.
fn int(comptime T: type, v: toml.Value, path: []const u8, min: f64, max: f64) ?T {
    const n = v.num(path) orelse return null;
    if (std.math.isNan(n)) return null;
    return @trunc(std.math.clamp(n, min, max));
}

fn fromToml(arena: Allocator, v: toml.Value) !Config {
    var cfg: Config = .{};
    if (v.str("font.normal.family")) |s| cfg.font_family = s;
    if (v.num("font.size")) |n| if (n >= 1 and n <= 200) {
        cfg.font_size = @floatCast(n);
    };
    if (int(usize, v, "window.dimensions.columns", 0, 1000)) |n| if (n >= 2) {
        cfg.cols = n;
    };
    if (int(usize, v, "window.dimensions.lines", 0, 1000)) |n| if (n >= 1) {
        cfg.lines = n;
    };
    if (int(i32, v, "window.padding.x", 0, 500)) |n| cfg.pad_x = n;
    if (int(i32, v, "window.padding.y", 0, 500)) |n| cfg.pad_y = n;
    if (v.boolAt("window.dynamic_padding")) |b| cfg.dynamic_padding = b;
    if (v.boolAt("window.dynamic_title")) |b| cfg.dynamic_title = b;
    if (v.str("window.title")) |s| cfg.title = s;
    if (v.str("window.startup_mode")) |s| {
        cfg.start_maximized = std.mem.eql(u8, s, "Maximized");
        cfg.start_fullscreen = std.mem.eql(u8, s, "Fullscreen");
    }
    if (int(usize, v, "scrolling.history", 0, 1_000_000)) |n| cfg.history = n;
    if (int(i32, v, "scrolling.multiplier", 0, 1000)) |n| cfg.scroll_multiplier = n;
    if (v.boolAt("selection.save_to_clipboard")) |b| cfg.copy_on_select = b;
    if (v.str("selection.semantic_escape_chars")) |s| cfg.separators = s;
    if (v.boolAt("general.live_config_reload")) |b| cfg.live_reload = b;
    if (v.str("general.working_directory")) |s| {
        if (!std.mem.eql(u8, s, "None")) cfg.cwd = s;
    }

    const shape = v.str("cursor.style.shape") orelse v.str("cursor.style") orelse "Block";
    if (std.mem.eql(u8, shape, "Beam")) cfg.cursor.shape = .beam;
    if (std.mem.eql(u8, shape, "Underline")) cfg.cursor.shape = .underline;
    if (v.str("cursor.style.blinking")) |s| {
        cfg.cursor.blink = std.mem.eql(u8, s, "On") or std.mem.eql(u8, s, "Always");
    }
    if (int(u32, v, "cursor.blink_interval", 10, 60_000)) |n| cfg.blink_interval = n;
    if (v.boolAt("cursor.unfocused_hollow")) |b| cfg.unfocused_hollow = b;

    const p = &cfg.colors;
    if (color(v, "colors.primary.foreground")) |x| p.fg = x;
    if (color(v, "colors.primary.background")) |x| p.bg = x;
    if (color(v, "colors.cursor.cursor")) |x| p.cursor = x;
    const names = [_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };
    inline for (names, 0..) |n, i| {
        if (color(v, "colors.normal." ++ n)) |x| p.table[i] = x;
        if (color(v, "colors.bright." ++ n)) |x| p.table[i + 8] = x;
    }
    for (v.list("colors.indexed_colors")) |e| {
        const i = int(usize, e, "index", 0, 255) orelse continue;
        p.table[i] = color(e, "color") orelse continue;
    }

    const shell = v.get("terminal.shell") orelse v.get("shell");
    if (shell) |s| if (try command(arena, s)) |argv| {
        cfg.shell = argv;
    };
    if (v.get("env")) |e| if (e == .table) {
        var list: std.ArrayList([2][]const u8) = .empty;
        for (e.table.keys(), e.table.values()) |k, x| {
            if (x == .string) try list.append(arena, .{ k, x.string });
        }
        cfg.env = list.items;
    };

    var all: std.ArrayList(input.Binding) = .empty;
    const user = v.list("keyboard.bindings");
    var i = user.len;
    // The last matching user binding wins, then the defaults.
    while (i > 0) {
        i -= 1;
        if (try binding(arena, user[i])) |b| try all.append(arena, b);
    }
    try all.appendSlice(arena, &input.default_bindings);
    cfg.bindings = all.items;

    var mall: std.ArrayList(input.MouseBinding) = .empty;
    const muser = v.list("mouse.bindings");
    var mi = muser.len;
    while (mi > 0) {
        mi -= 1;
        if (try mouseBinding(arena, muser[mi])) |b| try mall.append(arena, b);
    }
    cfg.mouse_bindings = mall.items;
    return cfg;
}

/// Arguments from "program" or { program, args }.
fn command(arena: Allocator, v: toml.Value) !?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, if (v == .string) v.string else v.str("program") orelse return null);
    for (v.list("args")) |a| if (a == .string) try out.append(arena, a.string);
    return out.items;
}

fn binding(arena: Allocator, v: toml.Value) !?input.Binding {
    const name = v.str("key") orelse return null;
    const key = input.keyFromName(name) orelse {
        std.log.warn("unknown key {s}", .{name});
        return null;
    };
    const mods = input.parseMods(v.str("mods") orelse "");
    const mode = if (v.str("mode")) |m| input.parseModeFilter(m) else input.ModeFilter{};
    if (v.str("chars")) |s| return .{ .key = key, .mods = mods, .mode = mode, .action = .{ .chars = s } };
    if (v.get("command")) |x| {
        return .{ .key = key, .mods = mods, .mode = mode, .action = .{ .command = try command(arena, x) orelse return null } };
    }
    const a = v.str("action") orelse return null;
    const act = input.actions.get(a) orelse {
        std.log.warn("action {s} is not supported yet", .{a});
        return null;
    };
    return .{ .key = key, .mods = mods, .mode = mode, .action = act };
}

fn mouseBinding(arena: Allocator, v: toml.Value) !?input.MouseBinding {
    const bname = v.str("mouse") orelse return null;
    const button = input.parseMouseButton(bname) orelse return null;
    const mods = input.parseMods(v.str("mods") orelse "");
    const mode = if (v.str("mode")) |m| input.parseModeFilter(m) else input.ModeFilter{};
    if (v.str("chars")) |s| return .{ .button = button, .mods = mods, .mode = mode, .action = .{ .chars = s } };
    if (v.get("command")) |x| {
        return .{ .button = button, .mods = mods, .mode = mode, .action = .{ .command = try command(arena, x) orelse return null } };
    }
    const a = v.str("action") orelse return null;
    const act = input.actions.get(a) orelse return null;
    return .{ .button = button, .mods = mods, .mode = mode, .action = act };
}

test "settings from TOML" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var p: toml.Parser = .{ .arena = arena, .s =
        \\[terminal.shell]
        \\program = "sh"
        \\args = ["-c", "a b"]
        \\[window]
        \\dimensions = { columns = 100, lines = 0 }
        \\[font]
        \\normal = { family = "Test Mono" }
        \\[cursor]
        \\style = { shape = "Beam", blinking = "On" }
        \\[colors.normal]
        \\red = "#010203"
        \\[[keyboard.bindings]]
        \\key = "N"
        \\mods = "Control|Shift"
        \\action = "CreateNewWindow"
        \\[[keyboard.bindings]]
        \\key = "V"
        \\mods = "Control|Shift"
        \\action = "None"
        \\[[keyboard.bindings]]
        \\key = "K"
        \\mode = "~Alt|Vi"
        \\action = "ScrollLineUp"
        \\[[mouse.bindings]]
        \\mouse = "Middle"
        \\mods = "Control"
        \\action = "Paste"
    };
    const cfg = try fromToml(arena, try p.parse());
    const eq = std.testing.expectEqual;
    try std.testing.expectEqualStrings("Test Mono", cfg.font_family);
    try eq(3, cfg.shell.len);
    try std.testing.expectEqualStrings("a b", cfg.shell[2]);
    try eq(100, cfg.cols);
    try eq(24, cfg.lines);
    try eq(.beam, cfg.cursor.shape);
    try eq(palette.hex(0x010203), cfg.colors.table[1]);
    const mods: input.Mods = .{ .ctrl = true, .shift = true };
    try eq(.new_window, std.meta.activeTag(cfg.action(.char('N'), mods, .{}).?));
    try eq(.none, std.meta.activeTag(cfg.action(.char('V'), mods, .{}).?));
    try eq(.copy, std.meta.activeTag(cfg.action(.char('C'), mods, .{}).?));
    try eq(.scroll_line_up, std.meta.activeTag(cfg.action(.char('K'), .{}, .{ .vi = true }).?));
    try eq(null, cfg.action(.char('K'), .{}, .{ .vi = true, .alt = true }));
    try eq(.paste, std.meta.activeTag(cfg.mouseAction(.middle, .{ .ctrl = true }, .{}).?));
}
