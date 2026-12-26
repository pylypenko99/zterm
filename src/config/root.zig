//! Loads alacritty.toml into the settings zterm understands.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const input = @import("input");
pub const modules = @import("modules.zig");
const toml = core.toml;
const palette = core.palette;

const windows = builtin.os.tag == .windows;
const Allocator = std.mem.Allocator;

pub const RendererMode = modules.RendererMode;
pub const Theme = modules.Theme;

/// Full, categorized, documented TOML configuration template embedded from `docs/zterm.example.toml`.
pub const template_toml = @embedFile("default_config");

/// Path to the user-specific configuration file (`~/.config/zterm/zterm.toml` on Linux).
pub fn userConfigPath(arena: Allocator, sys: System) ![]const u8 {
    if (windows) {
        const base = sys.env.get("APPDATA") orelse ".";
        return std.mem.concat(arena, u8, &.{ base, "\\zterm\\zterm.toml" });
    }
    const base = sys.env.get("XDG_CONFIG_HOME") orelse try std.mem.concat(arena, u8, &.{ sys.env.get("HOME") orelse ".", "/.config" });
    return std.mem.concat(arena, u8, &.{ base, "/zterm/zterm.toml" });
}

pub const FontAntialias = enum { lcd, grayscale, none };

pub const Config = struct {
    font_family: []const u8 = if (windows) "Consolas" else "monospace",
    font_bold: ?[]const u8 = null,
    font_italic: ?[]const u8 = null,
    font_bold_italic: ?[]const u8 = null,
    font_offset_x: i32 = 0,
    font_offset_y: i32 = 0,
    /// Glyph smoothing on Linux. Windows uses the DirectWrite settings.
    font_antialias: FontAntialias = .grayscale,
    /// Points.
    font_size: f32 = 11.25,
    ligatures: bool = true,
    cols: usize = 80,
    lines: usize = 24,
    pad_x: i32 = 0,
    pad_y: i32 = 0,
    dynamic_padding: bool = false,
    opacity: f32 = 1.0,
    opacity_cells: bool = false,
    blur: bool = false,
    renderer: RendererMode = .shm,
    gamma_blending: bool = false,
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
    confirm_multiline_paste: bool = true,
    notify_threshold_sec: u32 = 10,
    bell_duration_ms: u32 = 0,
    bell_color: palette.Rgb = palette.hex(0xffffff),
    bell_command: []const []const u8 = &.{},
    separators: []const u8 = core.selection.default_separators,
    colors: palette.Palette = .{},
    colors_light: ?palette.Palette = null,
    theme: Theme = .dark,
    modules: modules.Modules = .{},
    shell: []const []const u8 = &.{if (windows) "powershell.exe" else "/bin/sh"},
    shell_explicit: bool = false,
    cwd: ?[]const u8 = null,
    live_reload: bool = true,
    save_session: bool = false,
    session_file: []const u8 = "",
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

/// Path of the configuration file: prefers `zterm/zterm.toml`, then `alacritty/alacritty.toml`,
/// then `/etc/xdg/zterm/zterm.toml` on Linux, falling back to `userConfigPath`.
pub fn defaultPath(arena: Allocator, sys: System) ![]const u8 {
    const zp = try userConfigPath(arena, sys);
    if (modified(sys, zp) != null) return zp;
    if (windows) {
        const base = sys.env.get("APPDATA") orelse ".";
        return std.mem.concat(arena, u8, &.{ base, "\\alacritty\\alacritty.toml" });
    }
    const base = sys.env.get("XDG_CONFIG_HOME") orelse try std.mem.concat(arena, u8, &.{ sys.env.get("HOME") orelse ".", "/.config" });
    const ap = try std.mem.concat(arena, u8, &.{ base, "/alacritty/alacritty.toml" });
    if (modified(sys, ap) != null) return ap;
    const sys_cfg = "/etc/xdg/zterm/zterm.toml";
    if (modified(sys, sys_cfg) != null) return sys_cfg;
    return zp;
}

/// Writes the embedded full configuration template to `target_path` (or `userConfigPath`).
/// Returns `error.AlreadyExists` if the file exists and `overwrite` is false.
pub fn writeDefaultConfig(arena: Allocator, sys: System, target_path: ?[]const u8, overwrite: bool) ![]const u8 {
    const path = target_path orelse try userConfigPath(arena, sys);
    if (!overwrite and modified(sys, path) != null) return error.AlreadyExists;
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    }
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = template_toml });
    return path;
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

/// Determines the default shell from environment (`ZTERM_SHELL`, `SHELL`, or `pwsh.exe` on Windows).
pub fn defaultShell(arena: Allocator, sys: System) []const []const u8 {
    if (sys.env.get("ZTERM_SHELL")) |s| if (s.len > 0) {
        const dup = arena.dupe(u8, s) catch return &.{if (windows) "powershell.exe" else "/bin/sh"};
        const slice = arena.alloc([]const u8, 1) catch return &.{dup};
        slice[0] = dup;
        return slice;
    };
    if (windows) {
        if (sys.env.get("PATH")) |path_env| {
            var it = std.mem.tokenizeScalar(u8, path_env, ';');
            while (it.next()) |dir| {
                const cand = std.mem.concat(arena, u8, &.{ dir, "\\pwsh.exe" }) catch continue;
                if (modified(sys, cand) != null) {
                    const slice = arena.alloc([]const u8, 1) catch return &.{"pwsh.exe"};
                    slice[0] = "pwsh.exe";
                    return slice;
                }
            }
        }
        return &.{"powershell.exe"};
    }
    if (sys.env.get("SHELL")) |s| if (s.len > 0) {
        const dup = arena.dupe(u8, s) catch return &.{"/bin/sh"};
        const slice = arena.alloc([]const u8, 1) catch return &.{dup};
        slice[0] = dup;
        return slice;
    };
    return &.{"/bin/sh"};
}

pub fn defaultConfig(arena: Allocator, sys: System) Config {
    var cfg: Config = .{};
    cfg.shell = defaultShell(arena, sys);
    return cfg;
}

/// All memory comes from `arena` and lives as long as the returned configuration.
pub fn load(arena: Allocator, sys: System, path: []const u8) !Config {
    var cfg = try fromToml(arena, try loadTree(arena, sys, path, 0));
    if (!cfg.shell_explicit) cfg.shell = defaultShell(arena, sys);
    return cfg;
}

pub fn loadOrDefault(arena: Allocator, sys: System, path: []const u8) Config {
    return load(arena, sys, path) catch defaultConfig(arena, sys);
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
    if (v.str("font.bold.family")) |s| if (s.len > 0) {
        cfg.font_bold = s;
    };
    if (v.str("font.italic.family")) |s| if (s.len > 0) {
        cfg.font_italic = s;
    };
    if (v.str("font.bold_italic.family")) |s| if (s.len > 0) {
        cfg.font_bold_italic = s;
    };
    if (int(i32, v, "font.offset.x", -64, 64)) |n| cfg.font_offset_x = n;
    if (int(i32, v, "font.offset.y", -64, 64)) |n| cfg.font_offset_y = n;
    if (v.get("font.antialias")) |x| {
        if (if (x == .string) std.meta.stringToEnum(FontAntialias, x.string) else null) |mode| {
            cfg.font_antialias = mode;
        } else {
            std.log.warn("font.antialias must be \"lcd\", \"grayscale\" or \"none\", using \"{s}\"", .{@tagName(cfg.font_antialias)});
        }
    }
    if (v.num("font.size")) |n| if (n >= 1 and n <= 200) {
        cfg.font_size = @floatCast(n);
    };
    if (v.boolAt("font.ligatures")) |b| cfg.ligatures = b;
    if (int(usize, v, "window.dimensions.columns", 0, 1000)) |n| if (n >= 2) {
        cfg.cols = n;
    };
    if (int(usize, v, "window.dimensions.lines", 0, 1000)) |n| if (n >= 1) {
        cfg.lines = n;
    };
    if (int(i32, v, "window.padding.x", 0, 500)) |n| cfg.pad_x = n;
    if (int(i32, v, "window.padding.y", 0, 500)) |n| cfg.pad_y = n;
    if (v.boolAt("window.dynamic_padding")) |b| cfg.dynamic_padding = b;
    if (v.num("window.opacity")) |n| if (!std.math.isNan(n)) {
        cfg.opacity = @floatCast(std.math.clamp(n, 0.0, 1.0));
    };
    if (v.boolAt("window.opacity_cells")) |b| cfg.opacity_cells = b;
    if (v.boolAt("window.blur")) |b| cfg.blur = b;
    if (v.str("window.renderer")) |s| {
        if (std.mem.eql(u8, s, "gpu")) cfg.renderer = .gpu else if (std.mem.eql(u8, s, "auto")) cfg.renderer = .auto else if (std.mem.eql(u8, s, "shm")) cfg.renderer = .shm;
    }
    if (v.boolAt("window.gamma_blending")) |b| cfg.gamma_blending = b;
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
    if (v.boolAt("terminal.confirm_multiline_paste")) |b| cfg.confirm_multiline_paste = b;
    if (v.boolAt("paste.confirm_multiline")) |b| cfg.confirm_multiline_paste = b;
    if (int(u32, v, "bell.notify_threshold_sec", 0, 3600)) |n| cfg.notify_threshold_sec = n;
    if (int(u32, v, "bell.duration", 0, 5000)) |n| cfg.bell_duration_ms = n;
    if (color(v, "bell.color")) |x| cfg.bell_color = x;
    if (v.get("bell.command")) |bc| if (try command(arena, bc)) |argv| {
        cfg.bell_command = argv;
    };
    if (int(u32, v, "notifications.threshold_sec", 0, 3600)) |n| cfg.notify_threshold_sec = n;
    if (v.str("colors.theme")) |s| {
        if (std.mem.eql(u8, s, "light")) cfg.theme = .light else if (std.mem.eql(u8, s, "dark")) cfg.theme = .dark;
    }
    if (v.boolAt("general.live_config_reload")) |b| cfg.live_reload = b;
    if (v.boolAt("general.save_session")) |b| cfg.save_session = b;
    if (v.str("general.session_file")) |s| cfg.session_file = s;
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
    if (v.get("colors.light") != null) {
        var lp = palette.lightDefault();
        if (color(v, "colors.light.primary.foreground")) |x| lp.fg = x;
        if (color(v, "colors.light.primary.background")) |x| lp.bg = x;
        if (color(v, "colors.light.cursor.cursor")) |x| lp.cursor = x;
        inline for (names, 0..) |n, i| {
            if (color(v, "colors.light.normal." ++ n)) |x| lp.table[i] = x;
            if (color(v, "colors.light.bright." ++ n)) |x| lp.table[i + 8] = x;
        }
        cfg.colors_light = lp;
    }

    const shell = v.get("terminal.shell") orelse v.get("shell");
    if (shell) |s| if (try command(arena, s)) |argv| {
        cfg.shell = argv;
        cfg.shell_explicit = true;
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

    // Seed module defaults from legacy alacritty.toml keys, then let [modules.*] override them.
    cfg.modules.ligatures.enabled = cfg.ligatures;
    cfg.modules.appearance.opacity = cfg.opacity;
    cfg.modules.appearance.opacity_cells = cfg.opacity_cells;
    cfg.modules.appearance.blur = cfg.blur;
    cfg.modules.renderer.backend = cfg.renderer;
    cfg.modules.renderer.gamma_blending = cfg.gamma_blending;
    cfg.modules.paste_guard.confirm_multiline = cfg.confirm_multiline_paste;
    cfg.modules.notifications.long_command_sec = cfg.notify_threshold_sec;
    cfg.modules.theme.mode = cfg.theme;

    cfg.modules = modules.parseFromToml(arena, v, cfg.modules);

    // Sync convenience top-level mirrors from resolved module config.
    cfg.ligatures = cfg.modules.ligatures.enabled;
    cfg.opacity = if (cfg.modules.appearance.enabled) cfg.modules.appearance.opacity else 1.0;
    cfg.opacity_cells = cfg.modules.appearance.enabled and cfg.modules.appearance.opacity_cells;
    cfg.blur = cfg.modules.appearance.enabled and cfg.modules.appearance.blur;
    cfg.renderer = cfg.modules.renderer.backend;
    cfg.gamma_blending = cfg.modules.renderer.gamma_blending;
    cfg.confirm_multiline_paste = cfg.modules.paste_guard.enabled and cfg.modules.paste_guard.confirm_multiline;
    cfg.notify_threshold_sec = cfg.modules.notifications.long_command_sec;
    cfg.theme = cfg.modules.theme.mode;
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
        \\opacity = 0.85
        \\blur = true
        \\renderer = "auto"
        \\[font]
        \\normal = { family = "Test Mono" }
        \\ligatures = false
        \\[terminal]
        \\confirm_multiline_paste = false
        \\[notifications]
        \\threshold_sec = 5
        \\[cursor]
        \\style = { shape = "Beam", blinking = "On" }
        \\[colors]
        \\theme = "light"
        \\[colors.normal]
        \\red = "#010203"
        \\[colors.light.primary]
        \\background = "#fafafa"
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
    try eq(false, cfg.ligatures);
    try eq(true, cfg.blur);
    try eq(.auto, cfg.renderer);
    try eq(false, cfg.confirm_multiline_paste);
    try eq(@as(u32, 5), cfg.notify_threshold_sec);
    try eq(.light, cfg.theme);
    try eq(palette.hex(0xfafafa), cfg.colors_light.?.bg);
    try std.testing.expectApproxEqAbs(@as(f32, 0.85), cfg.opacity, 0.001);
    const mods: input.Mods = .{ .ctrl = true, .shift = true };
    try eq(.new_window, std.meta.activeTag(cfg.action(.char('N'), mods, .{}).?));
    try eq(.none, std.meta.activeTag(cfg.action(.char('V'), mods, .{}).?));
    try eq(.copy, std.meta.activeTag(cfg.action(.char('C'), mods, .{}).?));
    try eq(.scroll_line_up, std.meta.activeTag(cfg.action(.char('K'), .{}, .{ .vi = true }).?));
    try eq(null, cfg.action(.char('K'), .{}, .{ .vi = true, .alt = true }));
    try eq(.middle, input.parseMouseButton("Middle").?);
    try eq(.paste, std.meta.activeTag(cfg.mouseAction(.middle, .{ .ctrl = true }, .{}).?));
}

test "modular config: minimal preset, overrides, setEnabled, and formatStatus" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var p: toml.Parser = .{ .arena = arena, .s =
        \\[modules]
        \\preset = "minimal"
        \\[modules.links]
        \\enabled = true
        \\direct_click = false
        \\[modules.graphics]
        \\enabled = true
        \\sixel = false
        \\max_memory_mb = 32
        \\[modules.renderer]
        \\backend = "auto"
        \\row_cache = false
    };
    const cfg = try fromToml(arena, try p.parse());
    try std.testing.expect(cfg.modules.links.enabled);
    try std.testing.expect(!cfg.modules.links.direct_click);
    try std.testing.expect(cfg.modules.graphics.enabled);
    try std.testing.expect(!cfg.modules.graphics.sixel);
    try std.testing.expectEqual(@as(u32, 32), cfg.modules.graphics.max_memory_mb);
    try std.testing.expect(!cfg.modules.vi_mode.enabled);
    try std.testing.expect(!cfg.modules.command_palette.enabled);
    try std.testing.expect(!cfg.modules.ligatures.enabled);
    try std.testing.expectEqual(RendererMode.auto, cfg.renderer);
    try std.testing.expect(!cfg.modules.renderer.row_cache);

    var m = cfg.modules;
    try std.testing.expect(m.setEnabled("vi_mode", .on));
    try std.testing.expect(m.vi_mode.enabled);
    try std.testing.expect(m.setEnabled("vi_mode", .toggle));
    try std.testing.expect(!m.vi_mode.enabled);
    try std.testing.expect(!m.setEnabled("nonexistent", .on));

    var status: std.ArrayList(u8) = .empty;
    defer status.deinit(std.testing.allocator);
    try m.formatStatus(std.testing.allocator, &status);
    try std.testing.expect(std.mem.find(u8, status.items, "links: on\n") != null);
    try std.testing.expect(std.mem.find(u8, status.items, "vi_mode: off\n") != null);
}

test "default shell selection and opacity_cells" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(arena);
    try env.put("SHELL", "/usr/bin/zsh");
    const sys: System = .{ .io = std.testing.io, .env = &env };
    // Windows ignores SHELL, and without PATH there is no pwsh.exe to find.
    try std.testing.expectEqualStrings(if (windows) "powershell.exe" else "/usr/bin/zsh", defaultShell(arena, sys)[0]);

    try env.put("ZTERM_SHELL", "/usr/bin/fish");
    try std.testing.expectEqualStrings("/usr/bin/fish", defaultShell(arena, sys)[0]);

    var p: toml.Parser = .{ .arena = arena, .s =
        \\[window]
        \\opacity = 0.75
        \\opacity_cells = true
        \\[terminal.shell]
        \\program = "nu"
    };
    const cfg = try fromToml(arena, try p.parse());
    try std.testing.expect(cfg.shell_explicit);
    try std.testing.expectEqualStrings("nu", cfg.shell[0]);
    try std.testing.expect(cfg.opacity_cells);
    try std.testing.expect(cfg.modules.appearance.opacity_cells);
}

test "embedded default config template parses cleanly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var p: toml.Parser = .{ .arena = arena, .s = template_toml };
    const cfg = try fromToml(arena, try p.parse());
    try std.testing.expectEqual(@as(usize, 80), cfg.cols);
    try std.testing.expectEqual(@as(usize, 24), cfg.lines);
    try std.testing.expectEqual(@as(usize, 10_000), cfg.history);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.opacity, 0.001);
    try std.testing.expectEqual(RendererMode.shm, cfg.renderer);
    try std.testing.expect(cfg.modules.links.enabled);
    try std.testing.expect(cfg.modules.kitty_keyboard.enabled);
    try std.testing.expect(cfg.colors_light != null);
    try std.testing.expectEqualStrings(core.selection.default_separators, cfg.separators);
}

test "font.antialias: all values, missing and invalid keys" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { text: []const u8, want: FontAntialias }{
        .{ .text = "[font]\nantialias = \"lcd\"\n", .want = .lcd },
        .{ .text = "[font]\nantialias = \"grayscale\"\n", .want = .grayscale },
        .{ .text = "[font]\nantialias = \"none\"\n", .want = .none },
        .{ .text = "[font]\nsize = 12\n", .want = .grayscale },
        .{ .text = "", .want = .grayscale },
        .{ .text = "[font]\nantialias = \"subpixel\"\n", .want = .grayscale },
        .{ .text = "[font]\nantialias = true\n", .want = .grayscale },
    };
    for (cases) |k| {
        var p: toml.Parser = .{ .arena = arena, .s = k.text };
        const cfg = try fromToml(arena, try p.parse());
        try std.testing.expectEqual(k.want, cfg.font_antialias);
        // Blending is a separate setting.
        try std.testing.expect(!cfg.gamma_blending);
    }
    // The template written by `zterm init-config` states the real default.
    try std.testing.expect(std.mem.find(u8, template_toml, "\nantialias = \"grayscale\"\n") != null);
}

test "font overrides, font offset, bell, gamma_blending, session, and custom hint rules" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var p: toml.Parser = .{ .arena = arena, .s =
        \\[general]
        \\save_session = true
        \\session_file = "/tmp/my-session.txt"
        \\[font]
        \\normal = { family = "Mono Base" }
        \\bold = { family = "Mono Bold" }
        \\italic = { family = "Mono Italic" }
        \\bold_italic = { family = "Mono BI" }
        \\offset = { x = 1, y = 2 }
        \\[bell]
        \\duration = 120
        \\color = "#ff5500"
        \\command = { program = "echo", args = ["ding"] }
        \\[window]
        \\gamma_blending = true
        \\[[modules.hints.rules]]
        \\regex = "(JIRA"
        \\[[modules.hints.rules]]
        \\regex = "JIRA-[0-9]+"
        \\action = "command"
        \\command = { program = "xdg-open", args = ["https://jira/{}"] }
    };
    const cfg = try fromToml(arena, try p.parse());
    try std.testing.expect(cfg.save_session);
    try std.testing.expectEqualStrings("/tmp/my-session.txt", cfg.session_file);
    try std.testing.expectEqualStrings("Mono Bold", cfg.font_bold.?);
    try std.testing.expectEqualStrings("Mono Italic", cfg.font_italic.?);
    try std.testing.expectEqualStrings("Mono BI", cfg.font_bold_italic.?);
    try std.testing.expectEqual(@as(i32, 1), cfg.font_offset_x);
    try std.testing.expectEqual(@as(i32, 2), cfg.font_offset_y);
    try std.testing.expectEqual(@as(u32, 120), cfg.bell_duration_ms);
    try std.testing.expectEqual(palette.hex(0xff5500), cfg.bell_color);
    try std.testing.expectEqual(@as(usize, 2), cfg.bell_command.len);
    try std.testing.expect(cfg.gamma_blending);
    try std.testing.expect(cfg.modules.renderer.gamma_blending);
    try std.testing.expectEqual(@as(usize, 1), cfg.modules.hints.rules.len);
    try std.testing.expectEqualStrings("JIRA-[0-9]+", cfg.modules.hints.rules[0].regex);
    try std.testing.expectEqual(core.hints.RuleAction.command, cfg.modules.hints.rules[0].action);
    try std.testing.expectEqual(@as(usize, 2), cfg.modules.hints.rules[0].command.len);
}
