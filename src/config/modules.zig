//! Modular feature registry: every subsystem in zterm is independently configurable
//! and toggleable via `[modules]` / `[modules.<name>]` in `zterm.toml` or `alacritty.toml`.
const std = @import("std");
const core = @import("core");
const toml = core.toml;

pub const Preset = enum { full, minimal };
pub const TabBarVisibility = enum { auto, always, never };
pub const RendererMode = enum { shm, gpu, auto, vulkan, opengl };
pub const Theme = enum { dark, light, auto };
pub const ToggleState = enum { on, off, toggle };

pub const Links = struct {
    enabled: bool = true,
    direct_click: bool = true,
    ctrl_click: bool = true,
    underline_on_hover: bool = true,
    osc8: bool = true,
    plain_urls: bool = true,
};

pub const Hints = struct {
    enabled: bool = true,
    urls: bool = true,
    paths: bool = true,
    git_sha: bool = true,
    ips: bool = true,
    uuids: bool = true,
    alphabet: []const u8 = core.url.hint_labels,
    rules: []const core.hints.CustomRule = &.{},
};

pub const Search = struct {
    enabled: bool = true,
    regex: bool = true,
    smart_case: bool = true,
};

pub const ViMode = struct {
    enabled: bool = true,
};

pub const CommandPalette = struct {
    enabled: bool = true,
    max_items: usize = 10,
};

pub const Mux = struct {
    enabled: bool = true,
    tabs: bool = true,
    splits: bool = true,
    show_tab_bar: TabBarVisibility = .auto,
    split_gap: i32 = 2,
    unfocused_split_opacity: f32 = 1.0,
};

pub const Scrollbar = struct {
    enabled: bool = false,
    width: i32 = 6,
    auto_hide: bool = true,
    min_thumb_px: i32 = 24,
};

pub const ShellIntegration = struct {
    enabled: bool = true,
    prompt_jumps: bool = true,
    copy_last_output: bool = true,
    pipe_pager: []const u8 = "",
    auto_inject: bool = false,
};

pub const Notifications = struct {
    enabled: bool = true,
    osc9: bool = true,
    osc99: bool = true,
    osc777: bool = true,
    progress_bar: bool = true,
    long_command_sec: u32 = 10,
    only_unfocused: bool = true,
};

pub const PasteGuard = struct {
    enabled: bool = true,
    confirm_multiline: bool = true,
    strip_escape: bool = true,
};

pub const Graphics = struct {
    enabled: bool = true,
    kitty: bool = true,
    sixel: bool = true,
    max_memory_mb: u32 = 64,
};

pub const BoxDraw = struct {
    enabled: bool = true,
    box_drawing: bool = true,
    block_elements: bool = true,
    powerline: bool = true,
};

pub const Ligatures = struct {
    enabled: bool = true,
};

pub const ColorEmoji = struct {
    enabled: bool = true,
};

pub const PrimarySelection = struct {
    enabled: bool = true,
    copy_on_select: bool = true,
    middle_click_paste: bool = true,
};

pub const FractionalScale = struct {
    enabled: bool = true,
};

pub const Ime = struct {
    enabled: bool = true,
};

pub const Appearance = struct {
    enabled: bool = true,
    opacity: f32 = 1.0,
    opacity_cells: bool = false,
    blur: bool = false,
};

pub const ThemeModule = struct {
    enabled: bool = true,
    mode: Theme = .dark,
    color_scheme_reporting: bool = true,
};

pub const Ipc = struct {
    enabled: bool = true,
    standalone_socket: bool = true,
};

pub const FontCache = struct {
    enabled: bool = true,
    max_idle_fonts: usize = 4,
    max_cached_glyphs: usize = 8192,
};

pub const Renderer = struct {
    enabled: bool = true,
    backend: RendererMode = .opengl,
    row_cache: bool = true,
    gamma_blending: bool = false,
    frame_coalesce_lower_us: u32 = 500,
    frame_coalesce_upper_us: u32 = 8000,
};

pub const KittyKeyboard = struct {
    enabled: bool = true,
};

pub const Modules = struct {
    links: Links = .{},
    hints: Hints = .{},
    search: Search = .{},
    vi_mode: ViMode = .{},
    command_palette: CommandPalette = .{},
    mux: Mux = .{},
    scrollbar: Scrollbar = .{},
    shell_integration: ShellIntegration = .{},
    notifications: Notifications = .{},
    paste_guard: PasteGuard = .{},
    graphics: Graphics = .{},
    boxdraw: BoxDraw = .{},
    ligatures: Ligatures = .{},
    color_emoji: ColorEmoji = .{},
    primary_selection: PrimarySelection = .{},
    fractional_scale: FractionalScale = .{},
    ime: Ime = .{},
    appearance: Appearance = .{},
    theme: ThemeModule = .{},
    ipc: Ipc = .{},
    font_cache: FontCache = .{},
    renderer: Renderer = .{},
    kitty_keyboard: KittyKeyboard = .{},

    /// Returns a bare-bones ultra-light preset with optional extras disabled.
    /// Individual `[modules.<name>]` sections can then re-enable specific features.
    pub fn minimal() Modules {
        var m: Modules = .{};
        inline for (@typeInfo(Modules).@"struct".field_names) |name| {
            @field(m, name).enabled = false;
        }
        m.renderer.enabled = true;
        m.renderer.row_cache = true;
        return m;
    }

    /// Toggles a module by name (`links`, `graphics`, `vi_mode`, ...).
    pub fn setEnabled(m: *Modules, name_in: []const u8, st: ToggleState) bool {
        inline for (@typeInfo(Modules).@"struct".field_names) |name| {
            if (std.mem.eql(u8, name_in, name)) {
                const ptr = &@field(m, name).enabled;
                ptr.* = switch (st) {
                    .on => true,
                    .off => false,
                    .toggle => !ptr.*,
                };
                return true;
            }
        }
        return false;
    }

    pub fn formatStatus(m: *const Modules, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        inline for (@typeInfo(Modules).@"struct".field_names) |name| {
            const on = @field(m, name).enabled;
            const line = try std.fmt.allocPrint(gpa, "{s}: {s}\n", .{ name, if (on) "on" else "off" });
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
        }
    }
};

fn parseEnum(comptime T: type, s: []const u8) ?T {
    return std.meta.stringToEnum(T, s);
}

fn clampNum(comptime T: type, v: toml.Value, path: []const u8, min: f64, max: f64) ?T {
    const n = v.num(path) orelse return null;
    if (std.math.isNan(n)) return null;
    return @intFromFloat(@trunc(std.math.clamp(n, min, max)));
}

/// Parses `[modules]` (optional `preset = "full" | "minimal"`) and all `[modules.<name>]` tables.
pub fn parseFromToml(arena: std.mem.Allocator, v: toml.Value, base: Modules) Modules {
    var m = base;
    if (v.str("modules.preset")) |ps| {
        if (std.mem.eql(u8, ps, "minimal")) m = Modules.minimal() else if (std.mem.eql(u8, ps, "full")) m = .{};
    }

    // Generic `enabled` flag + typed per-module overrides.
    inline for (@typeInfo(Modules).@"struct".field_names) |name| {
        const sub = v.get("modules." ++ name);
        if (sub) |sv| {
            if (sv.boolAt("enabled")) |b| @field(m, name).enabled = b;
        }
    }

    if (v.get("modules.links")) |sv| {
        if (sv.boolAt("direct_click")) |b| m.links.direct_click = b;
        if (sv.boolAt("ctrl_click")) |b| m.links.ctrl_click = b;
        if (sv.boolAt("underline_on_hover")) |b| m.links.underline_on_hover = b;
        if (sv.boolAt("osc8")) |b| m.links.osc8 = b;
        if (sv.boolAt("plain_urls")) |b| m.links.plain_urls = b;
    }
    if (v.get("modules.hints")) |sv| {
        if (sv.boolAt("urls")) |b| m.hints.urls = b;
        if (sv.boolAt("paths")) |b| m.hints.paths = b;
        if (sv.boolAt("git_sha")) |b| m.hints.git_sha = b;
        if (sv.boolAt("ips")) |b| m.hints.ips = b;
        if (sv.boolAt("uuids")) |b| m.hints.uuids = b;
        if (sv.str("alphabet")) |s| if (s.len > 0) {
            m.hints.alphabet = s;
        };
        const raw_rules = sv.list("rules");
        if (raw_rules.len > 0) {
            var rules: std.ArrayList(core.hints.CustomRule) = .empty;
            for (raw_rules) |rv| {
                const re = rv.str("regex") orelse continue;
                if (re.len == 0) continue;
                _ = core.regex.Regex.compile(re, true) catch |e| {
                    std.log.warn("[[modules.hints.rules]] is ignored, regex \"{s}\": {s}", .{ re, @errorName(e) });
                    continue;
                };
                const act_s = rv.str("action") orelse "copy";
                const act: core.hints.RuleAction = std.meta.stringToEnum(core.hints.RuleAction, act_s) orelse .copy;
                var cmd_items: []const []const u8 = &.{};
                if (rv.get("command")) |cv| {
                    var clist: std.ArrayList([]const u8) = .empty;
                    if (cv == .string) {
                        clist.append(arena, cv.string) catch {};
                    } else if (cv.str("program")) |prog| {
                        clist.append(arena, prog) catch {};
                        for (cv.list("args")) |a| {
                            if (a == .string) clist.append(arena, a.string) catch {};
                        }
                    }
                    cmd_items = clist.items;
                }
                rules.append(arena, .{ .regex = re, .action = act, .command = cmd_items }) catch {};
            }
            m.hints.rules = rules.items;
        }
    }
    if (v.get("modules.search")) |sv| {
        if (sv.boolAt("regex")) |b| m.search.regex = b;
        if (sv.boolAt("smart_case")) |b| m.search.smart_case = b;
    }
    if (v.get("modules.command_palette")) |sv| {
        if (clampNum(usize, sv, "max_items", 1, 50)) |n| m.command_palette.max_items = n;
    }
    if (v.get("modules.mux")) |sv| {
        if (sv.boolAt("tabs")) |b| m.mux.tabs = b;
        if (sv.boolAt("splits")) |b| m.mux.splits = b;
        if (sv.str("show_tab_bar")) |s| if (parseEnum(TabBarVisibility, s)) |e| {
            m.mux.show_tab_bar = e;
        };
        if (clampNum(i32, sv, "split_gap", 0, 24)) |n| m.mux.split_gap = n;
        if (sv.num("unfocused_split_opacity")) |n| if (!std.math.isNan(n)) {
            m.mux.unfocused_split_opacity = @floatCast(std.math.clamp(n, 0.2, 1.0));
        };
    }
    if (v.get("modules.scrollbar")) |sv| {
        if (clampNum(i32, sv, "width", 2, 24)) |n| m.scrollbar.width = n;
        if (sv.boolAt("auto_hide")) |b| m.scrollbar.auto_hide = b;
        if (clampNum(i32, sv, "min_thumb_px", 8, 120)) |n| m.scrollbar.min_thumb_px = n;
    }
    if (v.get("modules.shell_integration")) |sv| {
        if (sv.boolAt("prompt_jumps")) |b| m.shell_integration.prompt_jumps = b;
        if (sv.boolAt("copy_last_output")) |b| m.shell_integration.copy_last_output = b;
        if (sv.str("pipe_pager")) |s| m.shell_integration.pipe_pager = s;
        if (sv.boolAt("auto_inject")) |b| m.shell_integration.auto_inject = b;
    }
    if (v.get("modules.notifications")) |sv| {
        if (sv.boolAt("osc9")) |b| m.notifications.osc9 = b;
        if (sv.boolAt("osc99")) |b| m.notifications.osc99 = b;
        if (sv.boolAt("osc777")) |b| m.notifications.osc777 = b;
        if (sv.boolAt("progress_bar")) |b| m.notifications.progress_bar = b;
        if (clampNum(u32, sv, "long_command_sec", 0, 3600)) |n| m.notifications.long_command_sec = n;
        if (sv.boolAt("only_unfocused")) |b| m.notifications.only_unfocused = b;
    }
    if (v.get("modules.paste_guard")) |sv| {
        if (sv.boolAt("confirm_multiline")) |b| m.paste_guard.confirm_multiline = b;
        if (sv.boolAt("strip_escape")) |b| m.paste_guard.strip_escape = b;
    }
    if (v.get("modules.graphics")) |sv| {
        if (sv.boolAt("kitty")) |b| m.graphics.kitty = b;
        if (sv.boolAt("sixel")) |b| m.graphics.sixel = b;
        if (clampNum(u32, sv, "max_memory_mb", 1, 1024)) |n| m.graphics.max_memory_mb = n;
    }
    if (v.get("modules.boxdraw")) |sv| {
        if (sv.boolAt("box_drawing")) |b| m.boxdraw.box_drawing = b;
        if (sv.boolAt("block_elements")) |b| m.boxdraw.block_elements = b;
        if (sv.boolAt("powerline")) |b| m.boxdraw.powerline = b;
    }
    if (v.get("modules.primary_selection")) |sv| {
        if (sv.boolAt("copy_on_select")) |b| m.primary_selection.copy_on_select = b;
        if (sv.boolAt("middle_click_paste")) |b| m.primary_selection.middle_click_paste = b;
    }
    if (v.get("modules.appearance")) |sv| {
        if (sv.num("opacity")) |n| if (!std.math.isNan(n)) {
            m.appearance.opacity = @floatCast(std.math.clamp(n, 0.0, 1.0));
        };
        if (sv.boolAt("opacity_cells")) |b| m.appearance.opacity_cells = b;
        if (sv.boolAt("blur")) |b| m.appearance.blur = b;
    }
    if (v.get("modules.theme")) |sv| {
        if (sv.str("mode")) |s| if (parseEnum(Theme, s)) |e| {
            m.theme.mode = e;
        };
        if (sv.boolAt("color_scheme_reporting")) |b| m.theme.color_scheme_reporting = b;
    }
    if (v.get("modules.ipc")) |sv| {
        if (sv.boolAt("standalone_socket")) |b| m.ipc.standalone_socket = b;
    }
    if (v.get("modules.font_cache")) |sv| {
        if (clampNum(usize, sv, "max_idle_fonts", 0, 64)) |n| m.font_cache.max_idle_fonts = n;
        if (clampNum(usize, sv, "max_cached_glyphs", 0, 65536)) |n| m.font_cache.max_cached_glyphs = n;
    }
    if (v.get("modules.renderer")) |sv| {
        if (sv.str("backend")) |s| if (parseEnum(RendererMode, s)) |e| {
            m.renderer.backend = e;
        };
        if (sv.boolAt("row_cache")) |b| m.renderer.row_cache = b;
        if (sv.boolAt("gamma_blending")) |b| m.renderer.gamma_blending = b;
        if (clampNum(u32, sv, "frame_coalesce_lower_us", 0, 100_000)) |n| m.renderer.frame_coalesce_lower_us = n;
        if (clampNum(u32, sv, "frame_coalesce_upper_us", 0, 100_000)) |n| m.renderer.frame_coalesce_upper_us = n;
    }
    return m;
}
