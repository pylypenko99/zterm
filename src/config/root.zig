//! Loads zterm.toml (its own config; Alacritty-style keys are understood) into the settings zterm uses.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const input = @import("input");
pub const editor_toml = @import("editor_toml.zig");
pub const modules = @import("modules.zig");
pub const themes = @import("themes.zig");
pub const validate = @import("validate.zig");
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
pub const FontHinting = enum { none, slight, medium, full };
pub const WindowDecorations = enum { full, none };

pub const Profile = struct {
    name: []const u8,
    shell: ?[]const []const u8 = null,
    cwd: ?[]const u8 = null,
    title: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    font_family: ?[]const u8 = null,
    font_size: ?f32 = null,
    opacity: ?f32 = null,
    env: []const [2][]const u8 = &.{},
};

pub const Config = struct {
    font_family: []const u8 = if (windows) "Consolas" else "monospace",
    font_bold: ?[]const u8 = null,
    font_italic: ?[]const u8 = null,
    font_bold_italic: ?[]const u8 = null,
    font_offset_x: i32 = 0,
    font_offset_y: i32 = 0,
    font_glyph_offset_x: i32 = 0,
    font_glyph_offset_y: i32 = 0,
    builtin_box_drawing: bool = true,
    /// Glyph smoothing mode (FreeType on Linux, DirectWrite on Windows).
    font_antialias: FontAntialias = .grayscale,
    /// Font hinting level (FreeType on Linux, DirectWrite on Windows).
    font_hinting: FontHinting = .full,
    /// Outline stroke adjustment (-1.0..2.0; FreeType on Linux, DirectWrite on Windows).
    font_thickness: f32 = 0.0,
    /// Text coverage contrast curve exponent multiplier (0.1..4.0).
    font_contrast: f32 = 1.0,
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
    renderer: RendererMode = .opengl,
    gamma_blending: bool = false,
    title: []const u8 = "zterm",
    dynamic_title: bool = true,
    start_maximized: bool = false,
    start_fullscreen: bool = false,
    decorations: WindowDecorations = .full,
    window_class_instance: []const u8 = "zterm",
    window_class_general: []const u8 = "zterm",
    history: usize = 10_000,
    scroll_multiplier: i32 = 3,
    cursor: core.terminal.CursorStyle = .{},
    cursor_thickness: f32 = 0.15,
    cursor_vi_shape: ?core.terminal.CursorShape = null,
    blink_interval: u32 = 750,
    blink_timeout_sec: u32 = 5,
    unfocused_hollow: bool = true,
    draw_bold_with_bright: bool = false,
    hide_mouse_when_typing: bool = false,
    osc52: core.terminal.Osc52Policy = .only_copy,
    term: []const u8 = "xterm-256color",
    copy_on_select: bool = false,
    confirm_multiline_paste: bool = true,
    notify_threshold_sec: u32 = 10,
    bell_duration_ms: u32 = 0,
    bell_color: palette.Rgb = palette.hex(0xffffff),
    bell_command: []const []const u8 = &.{},
    separators: []const u8 = core.selection.default_separators,
    colors: palette.Palette = .{},
    colors_light: ?palette.Palette = null,
    color_scheme: ?[]const u8 = null,
    light_color_scheme: ?[]const u8 = null,
    theme: Theme = .dark,
    profiles: []const Profile = &.{},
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

    pub fn findProfile(cfg: *const Config, name: []const u8) ?*const Profile {
        for (cfg.profiles) |*p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }
};

/// What loading needs from the system.
pub const System = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
};

/// Path of zterm's own configuration file. Other terminals' configs (e.g. Alacritty) are never read:
/// `zterm/zterm.toml` in the user config dir, then `/etc/xdg/zterm/zterm.toml` on Linux,
/// falling back to `userConfigPath`. The result is always allocated with `arena`.
pub fn defaultPath(arena: Allocator, sys: System) ![]const u8 {
    const zp = try userConfigPath(arena, sys);
    if (modified(sys, zp) != null) return zp;
    if (!windows) {
        const sys_cfg = "/etc/xdg/zterm/zterm.toml";
        if (modified(sys, sys_cfg) != null) {
            arena.free(zp);
            return arena.dupe(u8, sys_cfg);
        }
    }
    return zp;
}

/// Like `defaultPath`, but on first run creates the user's `zterm.toml` from the embedded template.
/// Failure to write is not fatal: built-in defaults are used instead.
pub fn ensureDefaultPath(arena: Allocator, sys: System) ![]const u8 {
    const path = try defaultPath(arena, sys);
    if (modified(sys, path) == null) _ = writeDefaultConfig(arena, sys, path, false) catch {};
    return path;
}

/// Writes the embedded full configuration template to `target_path` (or `userConfigPath`).
/// Returns `error.AlreadyExists` if the file exists and `overwrite` is false.
pub fn writeDefaultConfig(arena: Allocator, sys: System, target_path: ?[]const u8, overwrite: bool) ![]const u8 {
    const path = target_path orelse try userConfigPath(arena, sys);
    if (!overwrite and modified(sys, path) != null) return error.AlreadyExists;
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) try std.Io.Dir.cwd().createDirPath(sys.io, dir);
    }
    // The template documents the Linux default font; use the Windows default there.
    const data = if (windows)
        try std.mem.replaceOwned(u8, arena, template_toml, "normal = { family = \"monospace\" }", "normal = { family = \"Consolas\" }")
    else
        template_toml;
    defer if (windows) arena.free(data);
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = path, .data = data });
    return path;
}

/// Last write time, null if the file does not exist.
pub fn modified(sys: System, path: []const u8) ?i96 {
    const s = std.Io.Dir.cwd().statFile(sys.io, path, .{}) catch return null;
    return s.mtime.nanoseconds;
}
pub const Loaded = struct {
    cfg: Config,
    imports: []const []const u8 = &.{},
};

pub fn expandHome(arena: Allocator, sys: ?System, raw: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, raw, "~/")) {
        if (sys) |s| {
            const home = s.env.get(if (windows) "USERPROFILE" else "HOME") orelse return raw;
            return std.mem.concat(arena, u8, &.{ home, "/", raw[2..] });
        }
    }
    return raw;
}

pub fn resolveImportPath(arena: Allocator, sys: System, base_file: []const u8, raw: []const u8) ![]const u8 {
    const home = sys.env.get(if (windows) "USERPROFILE" else "HOME") orelse ".";
    if (std.mem.startsWith(u8, raw, "~/")) {
        return std.mem.concat(arena, u8, &.{ home, "/", raw[2..] });
    }
    if (std.fs.path.isAbsolute(raw)) {
        return raw;
    }
    return std.mem.concat(arena, u8, &.{ std.fs.path.dirname(base_file) orelse ".", "/", raw });
}

fn loadTree(
    arena: Allocator,
    sys: System,
    path: []const u8,
    depth: u8,
    imports_out: ?*std.ArrayList([]const u8),
    stack: *std.ArrayList([]const u8),
) anyerror!toml.Value {
    const text = try std.Io.Dir.cwd().readFileAlloc(sys.io, path, arena, .limited(16 << 20));
    var p: toml.Parser = .{ .arena = arena, .s = text, .file = path };
    const own = p.parse() catch |e| {
        if (!builtin.is_test) std.log.err("{s}:{d}: {t}", .{ path, p.line(), e });
        return e;
    };
    const imports = if (own.get("general.import") != null) own.list("general.import") else own.list("import");
    if (imports.len == 0 or depth >= 5) return own;
    const table = try arena.create(toml.Table);
    table.* = .empty;
    const merged: toml.Value = .{ .table = table };

    try stack.append(arena, path);
    defer _ = stack.pop();

    for (imports) |i| if (i == .string and i.string.len > 0) {
        const full = try resolveImportPath(arena, sys, path, i.string);
        if (imports_out) |list| {
            var seen = false;
            for (list.items) |existing| {
                if (std.mem.eql(u8, existing, full)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try list.append(arena, full);
        }
        var is_cycle = false;
        for (stack.items) |active| {
            if (std.mem.eql(u8, active, full)) {
                is_cycle = true;
                break;
            }
        }
        if (is_cycle) continue;
        // Missing imports are skipped at runtime (as in Alacritty), but syntax/parse errors propagate.
        const sub = loadTree(arena, sys, full, depth + 1, imports_out, stack) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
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
pub fn loadWithImports(arena: Allocator, sys: System, path: []const u8) !Loaded {
    var imports: std.ArrayList([]const u8) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    const tree = try loadTree(arena, sys, path, 0, &imports, &stack);
    var cfg = try fromTomlWithSys(arena, sys, tree);
    if (!cfg.shell_explicit) cfg.shell = defaultShell(arena, sys);
    return .{ .cfg = cfg, .imports = imports.items };
}

pub fn loadOrDefaultWithImports(arena: Allocator, sys: System, path: []const u8) Loaded {
    return loadWithImports(arena, sys, path) catch .{ .cfg = defaultConfig(arena, sys), .imports = &.{} };
}

/// All memory comes from `arena` and lives as long as the returned configuration.
pub fn load(arena: Allocator, sys: System, path: []const u8) !Config {
    return (try loadWithImports(arena, sys, path)).cfg;
}

pub fn loadOrDefault(arena: Allocator, sys: System, path: []const u8) Config {
    return load(arena, sys, path) catch defaultConfig(arena, sys);
}

pub fn checkConfig(gpa: Allocator, sys: System, path: []const u8) !validate.Report {
    return validate.checkFile(gpa, sys, path);
}

pub fn parseColor(s: []const u8) ?palette.Rgb {
    if (std.mem.startsWith(u8, s, "0x") and s.len == 8) {
        return palette.hex(std.fmt.parseInt(u24, s[2..], 16) catch return null);
    }
    return palette.parse(s);
}

fn color(v: toml.Value, path: []const u8) ?palette.Rgb {
    const s = v.str(path) orelse return null;
    return parseColor(s);
}

pub fn parsePalette(v: toml.Value, prefix: []const u8, p: *palette.Palette) void {
    const tbl = v.get(prefix) orelse return;
    parsePaletteValue(tbl, p);
}

pub fn parsePaletteValue(tbl: toml.Value, p: *palette.Palette) void {
    if (color(tbl, "primary.foreground")) |x| p.fg = x;
    if (color(tbl, "primary.background")) |x| p.bg = x;
    if (color(tbl, "cursor.cursor")) |x| p.cursor = x;
    if (color(tbl, "cursor.text")) |x| p.cursor_text = x;
    if (color(tbl, "vi_mode_cursor.cursor")) |x| p.vi_cursor = x;
    if (color(tbl, "vi_mode_cursor.text")) |x| p.vi_cursor_text = x;
    // Alacritty alias `text`, overridden by `foreground` if both are present.
    if (color(tbl, "selection.text")) |x| p.selection.fg = x;
    if (color(tbl, "selection.foreground")) |x| p.selection.fg = x;
    if (color(tbl, "selection.background")) |x| p.selection.bg = x;
    const names = [_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };
    inline for (names, 0..) |n, i| {
        if (color(tbl, "normal." ++ n)) |x| p.table[i] = x;
        if (color(tbl, "bright." ++ n)) |x| p.table[i + 8] = x;
        if (color(tbl, "dim." ++ n)) |x| p.dim[i] = x;
    }
    for (tbl.list("indexed_colors")) |e| {
        const i = int(usize, e, "index", 0, 255) orelse continue;
        p.table[i] = color(e, "color") orelse continue;
    }
    if (color(tbl, "search.matches.foreground")) |x| p.search.match_fg = x;
    if (color(tbl, "search.matches.background")) |x| p.search.match_bg = x;
    if (color(tbl, "search.focused_match.foreground")) |x| p.search.focused_fg = x;
    if (color(tbl, "search.focused_match.background")) |x| p.search.focused_bg = x;
    if (color(tbl, "tabs.background")) |x| p.tabs.bg = x;
    if (color(tbl, "tabs.active_background")) |x| p.tabs.active_bg = x;
    if (color(tbl, "tabs.active_foreground")) |x| p.tabs.active_fg = x;
    if (color(tbl, "tabs.inactive_foreground")) |x| p.tabs.inactive_fg = x;
    if (color(tbl, "tabs.accent")) |x| p.tabs.accent = x;
    if (color(tbl, "tabs.separator")) |x| p.tabs.separator = x;
    if (color(tbl, "pane.active_border")) |x| p.pane.active_border = x;
    if (color(tbl, "pane.inactive_border")) |x| p.pane.inactive_border = x;
    if (color(tbl, "palette.background")) |x| p.palette_ui.bg = x;
    if (color(tbl, "palette.border")) |x| p.palette_ui.border = x;
    if (color(tbl, "palette.title")) |x| p.palette_ui.title = x;
    if (color(tbl, "palette.prompt_background")) |x| p.palette_ui.prompt_bg = x;
    if (color(tbl, "palette.foreground")) |x| p.palette_ui.fg = x;
    if (color(tbl, "palette.selected_background")) |x| p.palette_ui.selected_bg = x;
    if (color(tbl, "palette.selected_foreground")) |x| p.palette_ui.selected_fg = x;
    if (color(tbl, "palette.dim_foreground")) |x| p.palette_ui.dim_fg = x;
}

/// Number at `path` limited to min..max.
fn int(comptime T: type, v: toml.Value, path: []const u8, min: f64, max: f64) ?T {
    const n = v.num(path) orelse return null;
    if (std.math.isNan(n)) return null;
    return @trunc(std.math.clamp(n, min, max));
}

pub fn fromTomlTest(arena: Allocator, v: toml.Value) !Config {
    return fromTomlWithSys(arena, null, v);
}

fn fromToml(arena: Allocator, v: toml.Value) !Config {
    return fromTomlWithSys(arena, null, v);
}

fn fromTomlWithSys(arena: Allocator, sys: ?System, v: toml.Value) !Config {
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
    if (int(i32, v, "font.glyph_offset.x", -64, 64)) |n| cfg.font_glyph_offset_x = n;
    if (int(i32, v, "font.glyph_offset.y", -64, 64)) |n| cfg.font_glyph_offset_y = n;
    if (v.boolAt("font.builtin_box_drawing")) |b| cfg.builtin_box_drawing = b;
    if (v.get("font.antialias")) |x| {
        if (if (x == .string) std.meta.stringToEnum(FontAntialias, x.string) else null) |mode| {
            cfg.font_antialias = mode;
        } else {
            std.log.warn("font.antialias must be \"lcd\", \"grayscale\" or \"none\", using \"{s}\"", .{@tagName(cfg.font_antialias)});
        }
    }
    if (v.get("font.hinting")) |x| {
        if (if (x == .string) std.meta.stringToEnum(FontHinting, x.string) else null) |mode| {
            cfg.font_hinting = mode;
        } else {
            std.log.warn("font.hinting must be \"none\", \"slight\", \"medium\" or \"full\", using \"{s}\"", .{@tagName(cfg.font_hinting)});
        }
    }
    if (v.num("font.thickness")) |n| if (!std.math.isNan(n) and n >= -1.0 and n <= 2.0) {
        cfg.font_thickness = @floatCast(n);
    };
    if (v.num("font.contrast")) |n| if (!std.math.isNan(n) and n >= 0.1 and n <= 4.0) {
        cfg.font_contrast = @floatCast(n);
    };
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
        if (std.meta.stringToEnum(RendererMode, s)) |rm| cfg.renderer = rm;
    }
    if (v.boolAt("window.gamma_blending")) |b| cfg.gamma_blending = b;
    if (v.boolAt("window.dynamic_title")) |b| cfg.dynamic_title = b;
    if (v.str("window.title")) |s| cfg.title = s;
    if (v.str("window.startup_mode")) |s| {
        cfg.start_maximized = std.mem.eql(u8, s, "Maximized");
        cfg.start_fullscreen = std.mem.eql(u8, s, "Fullscreen");
    }
    if (v.str("window.decorations")) |s| {
        if (std.mem.eql(u8, s, "None")) cfg.decorations = .none else if (std.mem.eql(u8, s, "Full")) cfg.decorations = .full;
    }
    if (v.str("window.class.instance")) |s| if (s.len > 0) {
        cfg.window_class_instance = s;
    };
    if (v.str("window.class.general")) |s| if (s.len > 0) {
        cfg.window_class_general = s;
    };
    if (int(usize, v, "scrolling.history", 0, 1_000_000)) |n| cfg.history = n;
    if (int(i32, v, "scrolling.multiplier", 0, 1000)) |n| cfg.scroll_multiplier = n;
    if (v.boolAt("selection.save_to_clipboard")) |b| cfg.copy_on_select = b;
    if (v.str("selection.semantic_escape_chars")) |s| cfg.separators = s;
    if (v.boolAt("terminal.confirm_multiline_paste")) |b| cfg.confirm_multiline_paste = b;
    if (v.str("terminal.term")) |s| if (s.len > 0) {
        cfg.term = s;
    };
    if (v.str("terminal.osc52")) |s| {
        if (std.mem.eql(u8, s, "Disabled")) {
            cfg.osc52 = .disabled;
        } else if (std.mem.eql(u8, s, "OnlyCopy")) {
            cfg.osc52 = .only_copy;
        } else if (std.mem.eql(u8, s, "OnlyPaste")) {
            cfg.osc52 = .only_paste;
        } else if (std.mem.eql(u8, s, "CopyPaste")) {
            cfg.osc52 = .copy_paste;
        }
    }
    if (v.boolAt("mouse.hide_when_typing")) |b| cfg.hide_mouse_when_typing = b;
    if (v.boolAt("colors.draw_bold_text_with_bright_colors")) |b| cfg.draw_bold_with_bright = b;
    if (v.boolAt("paste.confirm_multiline")) |b| cfg.confirm_multiline_paste = b;
    if (int(u32, v, "bell.notify_threshold_sec", 0, 3600)) |n| cfg.notify_threshold_sec = n;
    if (int(u32, v, "bell.duration", 0, 5000)) |n| cfg.bell_duration_ms = n;
    if (color(v, "bell.color")) |x| cfg.bell_color = x;
    if (v.get("bell.command")) |bc| if (try command(arena, bc)) |argv| {
        cfg.bell_command = argv;
    };
    if (int(u32, v, "notifications.threshold_sec", 0, 3600)) |n| cfg.notify_threshold_sec = n;
    const explicit_theme = v.str("colors.theme");
    if (explicit_theme) |s| {
        if (std.mem.eql(u8, s, "light")) cfg.theme = .light else if (std.mem.eql(u8, s, "dark")) cfg.theme = .dark else if (std.mem.eql(u8, s, "auto")) cfg.theme = .auto;
    }
    if (v.boolAt("general.live_config_reload")) |b| cfg.live_reload = b;
    if (v.boolAt("general.save_session")) |b| cfg.save_session = b;
    if (v.str("general.session_file")) |s| cfg.session_file = s;
    if (v.str("general.working_directory")) |s| {
        if (!std.mem.eql(u8, s, "None")) cfg.cwd = try expandHome(arena, sys, s);
    }

    const shape = v.str("cursor.style.shape") orelse v.str("cursor.style") orelse "Block";
    if (std.mem.eql(u8, shape, "Beam")) cfg.cursor.shape = .beam;
    if (std.mem.eql(u8, shape, "Underline")) cfg.cursor.shape = .underline;
    if (v.str("cursor.style.blinking")) |s| {
        cfg.cursor.blink = std.mem.eql(u8, s, "On") or std.mem.eql(u8, s, "Always");
    }
    if (int(u32, v, "cursor.blink_interval", 10, 60_000)) |n| cfg.blink_interval = n;
    if (int(u32, v, "cursor.blink_timeout", 0, 3600)) |n| cfg.blink_timeout_sec = n;
    if (v.num("cursor.thickness")) |n| if (!std.math.isNan(n) and n >= 0.01 and n <= 1.0) {
        cfg.cursor_thickness = @floatCast(n);
    };
    if (v.str("cursor.vi_mode_style.shape") orelse v.str("cursor.vi_mode_style")) |vs| {
        if (std.mem.eql(u8, vs, "Block")) {
            cfg.cursor_vi_shape = .block;
        } else if (std.mem.eql(u8, vs, "Beam")) {
            cfg.cursor_vi_shape = .beam;
        } else if (std.mem.eql(u8, vs, "Underline")) {
            cfg.cursor_vi_shape = .underline;
        } else if (std.mem.eql(u8, vs, "None")) {
            cfg.cursor_vi_shape = null;
        }
    }
    if (v.boolAt("cursor.unfocused_hollow")) |b| cfg.unfocused_hollow = b;

    if (v.str("colors.scheme")) |s| if (s.len > 0) {
        cfg.color_scheme = s;
        const resolved = if (sys) |sy| themes.resolveTheme(arena, sy, s) else themes.builtinByName(s);
        if (resolved) |entry| {
            cfg.colors = entry.palette;
            if (explicit_theme == null) cfg.theme = if (entry.is_dark) .dark else .light;
        }
    };
    if (v.str("colors.light_scheme")) |s| if (s.len > 0) {
        cfg.light_color_scheme = s;
        const resolved = if (sys) |sy| themes.resolveTheme(arena, sy, s) else themes.builtinByName(s);
        if (resolved) |entry| {
            cfg.colors_light = entry.palette;
        }
    };
    parsePalette(v, "colors", &cfg.colors);
    if (v.get("colors.light") != null) {
        var lp = cfg.colors_light orelse palette.lightDefault();
        parsePalette(v, "colors.light", &lp);
        cfg.colors_light = lp;
    }

    if (v.get("profiles")) |pv| if (pv == .table) {
        var plist: std.ArrayList(Profile) = .empty;
        for (pv.table.keys(), pv.table.values()) |pname, entry| {
            if (entry != .table) continue;
            var prof: Profile = .{ .name = pname };
            if (entry.get("shell")) |sh| if (try command(arena, sh)) |argv| {
                prof.shell = argv;
            };
            if (entry.str("working_directory")) |s| if (s.len > 0 and !std.mem.eql(u8, s, "None")) {
                prof.cwd = try expandHome(arena, sys, s);
            };
            if (entry.str("title")) |s| if (s.len > 0) {
                prof.title = s;
            };
            if (entry.str("theme")) |s| if (s.len > 0) {
                prof.theme = s;
            };
            if (entry.str("font.family")) |s| if (s.len > 0) {
                prof.font_family = s;
            };
            if (entry.num("font.size")) |n| if (n >= 1 and n <= 200) {
                prof.font_size = @floatCast(n);
            };
            if (entry.num("opacity")) |n| if (!std.math.isNan(n)) {
                prof.opacity = @floatCast(std.math.clamp(n, 0.0, 1.0));
            };
            if (entry.get("env")) |ev| if (ev == .table) {
                var elist: std.ArrayList([2][]const u8) = .empty;
                for (ev.table.keys(), ev.table.values()) |k, x| {
                    if (x == .string) try elist.append(arena, .{ k, x.string });
                }
                prof.env = elist.items;
            };
            try plist.append(arena, prof);
        }
        cfg.profiles = plist.items;
    };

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
    cfg.modules.boxdraw.enabled = cfg.builtin_box_drawing;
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
    cfg.builtin_box_drawing = cfg.modules.boxdraw.enabled;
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
    try std.testing.expectEqual(RendererMode.opengl, cfg.renderer);
    try std.testing.expect(cfg.modules.links.enabled);
    try std.testing.expect(cfg.modules.kitty_keyboard.enabled);
    try std.testing.expect(cfg.colors_light != null);
    try std.testing.expectEqualStrings(core.selection.default_separators, cfg.separators);
}

test "renderer mode parses vulkan and opengl" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var p1: toml.Parser = .{ .arena = arena, .s = "[window]\nrenderer = \"vulkan\"\n" };
    const cfg1 = try fromToml(arena, try p1.parse());
    try std.testing.expectEqual(RendererMode.vulkan, cfg1.renderer);
    try std.testing.expectEqual(RendererMode.vulkan, cfg1.modules.renderer.backend);

    var p2: toml.Parser = .{ .arena = arena, .s = "[modules.renderer]\nbackend = \"opengl\"\n" };
    const cfg2 = try fromToml(arena, try p2.parse());
    try std.testing.expectEqual(RendererMode.opengl, cfg2.renderer);
    try std.testing.expectEqual(RendererMode.opengl, cfg2.modules.renderer.backend);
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

test "font.hinting, font.thickness, and font.contrast: all values, defaults, and bounds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { text: []const u8, hint: FontHinting, thick: f32, contrast: f32 }{
        .{ .text = "", .hint = .full, .thick = 0.0, .contrast = 1.0 },
        .{ .text = "[font]\nhinting = \"none\"\nthickness = -0.5\ncontrast = 0.5\n", .hint = .none, .thick = -0.5, .contrast = 0.5 },
        .{ .text = "[font]\nhinting = \"slight\"\nthickness = 0.0\ncontrast = 1.0\n", .hint = .slight, .thick = 0.0, .contrast = 1.0 },
        .{ .text = "[font]\nhinting = \"medium\"\nthickness = 1.25\ncontrast = 2.5\n", .hint = .medium, .thick = 1.25, .contrast = 2.5 },
        .{ .text = "[font]\nhinting = \"full\"\nthickness = 2.0\ncontrast = 4.0\n", .hint = .full, .thick = 2.0, .contrast = 4.0 },
        .{ .text = "[font]\nhinting = \"bogus\"\nthickness = 5.0\ncontrast = 0.05\n", .hint = .full, .thick = 0.0, .contrast = 1.0 },
        .{ .text = "[font]\nhinting = 1\nthickness = -2.0\ncontrast = 9.0\n", .hint = .full, .thick = 0.0, .contrast = 1.0 },
    };
    for (cases) |k| {
        var p: toml.Parser = .{ .arena = arena, .s = k.text };
        const cfg = try fromToml(arena, try p.parse());
        try std.testing.expectEqual(k.hint, cfg.font_hinting);
        try std.testing.expectApproxEqAbs(k.thick, cfg.font_thickness, 0.001);
        try std.testing.expectApproxEqAbs(k.contrast, cfg.font_contrast, 0.001);
    }
    try std.testing.expect(std.mem.find(u8, template_toml, "\nhinting = \"full\"\n") != null);
    try std.testing.expect(std.mem.find(u8, template_toml, "\nthickness = 0.0\n") != null);
    try std.testing.expect(std.mem.find(u8, template_toml, "\ncontrast = 1.0\n") != null);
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

test "selection and UI theme color sections parse for dark and light themes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var p: toml.Parser = .{ .arena = arena, .s =
        \\[colors.selection]
        \\text = "#111111"
        \\foreground = "#ffffff"
        \\background = "#008000"
        \\[colors.search.matches]
        \\foreground = "#aaaaaa"
        \\background = "#222222"
        \\[colors.search.focused_match]
        \\foreground = "#000000"
        \\background = "#ffcc00"
        \\[colors.tabs]
        \\background = "#101010"
        \\active_background = "#202020"
        \\active_foreground = "#eeeeee"
        \\inactive_foreground = "#888888"
        \\accent = "#00aaff"
        \\separator = "#333333"
        \\[colors.pane]
        \\active_border = "#00ffaa"
        \\inactive_border = "#444444"
        \\[colors.palette]
        \\background = "#1a1a1a"
        \\border = "#556677"
        \\title = "#ff9900"
        \\prompt_background = "#0f0f0f"
        \\foreground = "#cccccc"
        \\selected_background = "#223344"
        \\selected_foreground = "#ffffff"
        \\dim_foreground = "#777777"
        \\[colors.light.selection]
        \\background = "#cceeff"
        \\[colors.light.pane]
        \\active_border = "#0055cc"
    };
    const cfg = try fromToml(arena, try p.parse());
    try std.testing.expectEqual(palette.hex(0xffffff), cfg.colors.selection.fg.?);
    try std.testing.expectEqual(palette.hex(0x008000), cfg.colors.selection.bg.?);
    try std.testing.expectEqual(palette.hex(0xaaaaaa), cfg.colors.search.match_fg);
    try std.testing.expectEqual(palette.hex(0x222222), cfg.colors.search.match_bg);
    try std.testing.expectEqual(palette.hex(0xffcc00), cfg.colors.search.focused_bg);
    try std.testing.expectEqual(palette.hex(0x101010), cfg.colors.tabs.bg);
    try std.testing.expectEqual(palette.hex(0x202020), cfg.colors.tabs.active_bg.?);
    try std.testing.expectEqual(palette.hex(0x00ffaa), cfg.colors.pane.active_border);
    try std.testing.expectEqual(palette.hex(0x1a1a1a), cfg.colors.palette_ui.bg);
    try std.testing.expectEqual(palette.hex(0x223344), cfg.colors.palette_ui.selected_bg);
    try std.testing.expectEqual(@as(?palette.Rgb, null), cfg.colors_light.?.selection.fg);
    try std.testing.expectEqual(palette.hex(0xcceeff), cfg.colors_light.?.selection.bg.?);
    try std.testing.expectEqual(palette.hex(0x0055cc), cfg.colors_light.?.pane.active_border);
}

test "loadWithImports tracks missing imports and fails on syntax error in existing import" {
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
    const sys: System = .{ .io = std.testing.io, .env = &env };

    const main_path = try std.fmt.allocPrint(arena, "{s}/zterm.toml", .{base});
    const missing_path = try std.fmt.allocPrint(arena, "{s}/missing.toml", .{base});
    const theme_path = try std.fmt.allocPrint(arena, "{s}/theme.toml", .{base});

    // Missing import is skipped at runtime, yet recorded in imports list.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zterm.toml", .data = "import = [\"missing.toml\"]\n[window]\nopacity = 0.7\n" });
    const loaded = try loadWithImports(arena, sys, main_path);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), loaded.cfg.opacity, 0.001);
    try std.testing.expectEqual(@as(usize, 1), loaded.imports.len);
    try std.testing.expectEqualStrings(missing_path, loaded.imports[0]);

    // Syntax error in existing import propagates out of loadWithImports.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "theme.toml", .data = "[broken\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zterm.toml", .data = "import = [\"theme.toml\"]\n" });
    try std.testing.expectError(error.Syntax, loadWithImports(arena, sys, main_path));
    try std.testing.expect(modified(sys, theme_path) != null);
}

test "colors.scheme, colors.light_scheme, profiles, findProfile, and tilde expansion" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(arena);
    try env.put("HOME", "/home/tester");
    try env.put("USERPROFILE", "C:\\Users\\tester");
    const sys: System = .{ .io = std.testing.io, .env = &env };

    var p: toml.Parser = .{ .arena = arena, .s =
        \\[general]
        \\working_directory = "~/projects"
        \\[colors]
        \\scheme = "catppuccin-latte"
        \\light_scheme = "solarized-light"
        \\[colors.primary]
        \\foreground = "#112233"
        \\[profiles.dev]
        \\working_directory = "~/work"
        \\title = "Dev"
        \\theme = "tokyo-night"
        \\opacity = 0.9
        \\shell = { program = "/bin/sh", args = ["-l"] }
        \\[profiles.dev.font]
        \\family = "JetBrains Mono"
        \\size = 13.5
        \\[profiles.dev.env]
        \\EDITOR = "nvim"
    };
    const cfg = try fromTomlWithSys(arena, sys, try p.parse());
    try std.testing.expectEqualStrings(if (windows) "C:\\Users\\tester/projects" else "/home/tester/projects", cfg.cwd.?);
    try std.testing.expectEqualStrings("catppuccin-latte", cfg.color_scheme.?);
    try std.testing.expectEqualStrings("solarized-light", cfg.light_color_scheme.?);
    try std.testing.expectEqual(Theme.light, cfg.theme);
    try std.testing.expectEqual(palette.hex(0xeff1f5), cfg.colors.bg);
    try std.testing.expectEqual(palette.hex(0x112233), cfg.colors.fg);
    try std.testing.expectEqual(palette.hex(0xfdf6e3), cfg.colors_light.?.bg);

    const dev = cfg.findProfile("dev").?;
    try std.testing.expectEqualStrings(if (windows) "C:\\Users\\tester/work" else "/home/tester/work", dev.cwd.?);
    try std.testing.expectEqualStrings("Dev", dev.title.?);
    try std.testing.expectEqualStrings("tokyo-night", dev.theme.?);
    try std.testing.expectEqualStrings("JetBrains Mono", dev.font_family.?);
    try std.testing.expectApproxEqAbs(@as(f32, 13.5), dev.font_size.?, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), dev.opacity.?, 0.001);
    try std.testing.expectEqual(@as(usize, 2), dev.shell.?.len);
    try std.testing.expectEqual(@as(usize, 1), dev.env.len);
    try std.testing.expectEqualStrings("EDITOR", dev.env[0][0]);
    try std.testing.expectEqualStrings("nvim", dev.env[0][1]);
    try std.testing.expect(cfg.findProfile("missing") == null);
}

test "remaining alacritty.toml compatibility options parse cleanly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var p: toml.Parser = .{
        .arena = arena,
        .s =
        \\[font]
        \\builtin_box_drawing = false
        \\glyph_offset = { x = 2, y = -3 }
        \\[font.normal]
        \\family = "JetBrains Mono"
        \\style = "Regular"
        \\[window]
        \\decorations = "None"
        \\class = { instance = "my-zterm", general = "MyZterm" }
        \\[cursor]
        \\thickness = 0.35
        \\blink_timeout = 12
        \\vi_mode_style = { shape = "Underline", blinking = "Off" }
        \\[mouse]
        \\hide_when_typing = true
        \\[terminal]
        \\osc52 = "CopyPaste"
        \\[colors]
        \\draw_bold_text_with_bright_colors = true
        \\[colors.cursor]
        \\cursor = "#abcdef"
        \\text = "#010203"
        \\[colors.vi_mode_cursor]
        \\cursor = "#00ff88"
        \\text = "#111111"
        \\[colors.dim]
        \\red = "#550000"
        \\blue = "#000055"
    };
    const cfg = try fromTomlTest(arena, try p.parse());
    try std.testing.expect(!cfg.builtin_box_drawing);
    try std.testing.expect(!cfg.modules.boxdraw.enabled);
    try std.testing.expectEqual(@as(i32, 2), cfg.font_glyph_offset_x);
    try std.testing.expectEqual(@as(i32, -3), cfg.font_glyph_offset_y);
    try std.testing.expectEqual(WindowDecorations.none, cfg.decorations);
    try std.testing.expectEqualStrings("my-zterm", cfg.window_class_instance);
    try std.testing.expectEqualStrings("MyZterm", cfg.window_class_general);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), cfg.cursor_thickness, 0.001);
    try std.testing.expectEqual(@as(u32, 12), cfg.blink_timeout_sec);
    try std.testing.expectEqual(core.terminal.CursorShape.underline, cfg.cursor_vi_shape.?);
    try std.testing.expect(cfg.hide_mouse_when_typing);
    try std.testing.expectEqual(core.terminal.Osc52Policy.copy_paste, cfg.osc52);
    try std.testing.expect(cfg.draw_bold_with_bright);
    try std.testing.expectEqual(palette.hex(0x010203), cfg.colors.cursor_text.?);
    try std.testing.expectEqual(palette.hex(0x00ff88), cfg.colors.vi_cursor.?);
    try std.testing.expectEqual(palette.hex(0x111111), cfg.colors.vi_cursor_text.?);
    try std.testing.expectEqual(palette.hex(0x550000), cfg.colors.dim[1].?);
    try std.testing.expectEqual(palette.hex(0x000055), cfg.colors.dim[4].?);
}

test "auto theme, terminal.term, and shell_integration.auto_inject" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var p: toml.Parser = .{ .arena = arena, .s =
        \\[terminal]
        \\term = "zterm-direct"
        \\[colors]
        \\theme = "auto"
        \\[modules.shell_integration]
        \\auto_inject = true
    };
    const cfg = try fromTomlTest(arena, try p.parse());
    try std.testing.expectEqualStrings("zterm-direct", cfg.term);
    try std.testing.expectEqual(Theme.auto, cfg.theme);
    try std.testing.expectEqual(Theme.auto, cfg.modules.theme.mode);
    try std.testing.expect(cfg.modules.shell_integration.auto_inject);
}

test {
    _ = editor_toml;
    _ = themes;
    _ = validate;
}
