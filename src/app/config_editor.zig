//! OS-independent state machine for the graphical configuration editor overlay.
//! Supports 5 categories (46 live-editable settings), live preview, validation,
//! comment-preserving TOML patching, inline editing, keyboard/mouse control, and full revert/cancel.
const std = @import("std");
const core = @import("core");
const input = @import("input");
const config = @import("config");
const render = @import("render");

const Allocator = std.mem.Allocator;

pub const Category = enum(u8) {
    appearance = 0,
    font = 1,
    cursor_scroll = 2,
    mux_ui = 3,
    modules = 4,
};

pub const category_labels = [5][]const u8{
    "Appearance",
    "Font",
    "Cursor",
    "Mux & UI",
    "Modules",
};

pub const Result = struct {
    preview: bool = false,
    validate: bool = false,
    save: bool = false,
    revert: bool = false,
    redraw: bool = false,
};

pub const Field = enum {
    // Appearance (8)
    theme,
    opacity,
    opacity_cells,
    blur,
    pad_x,
    pad_y,
    dynamic_padding,
    gamma_blending,
    // Font (9)
    font_family,
    font_size,
    antialias,
    hinting,
    thickness,
    contrast,
    ligatures,
    offset_x,
    offset_y,
    // Cursor & Scroll (7)
    cursor_shape,
    cursor_blink,
    blink_interval,
    unfocused_hollow,
    history,
    scroll_multiplier,
    copy_on_select,
    // Mux & UI (6)
    show_tab_bar,
    split_gap,
    title,
    dynamic_title,
    live_reload,
    save_session,
    // Modules (16)
    mod_links,
    mod_hints,
    mod_search,
    mod_vi_mode,
    mod_command_palette,
    mod_mux,
    mod_shell_integration,
    mod_notifications,
    mod_paste_guard,
    mod_graphics,
    mod_boxdraw,
    mod_color_emoji,
    mod_primary_selection,
    mod_fractional_scale,
    mod_ime,
    mod_kitty_keyboard,
};

const appearance_fields = [_]Field{
    .theme, .opacity, .opacity_cells, .blur, .pad_x, .pad_y, .dynamic_padding, .gamma_blending,
};
const font_fields = [_]Field{
    .font_family, .font_size, .antialias, .hinting, .thickness, .contrast, .ligatures, .offset_x, .offset_y,
};
const cursor_fields = [_]Field{
    .cursor_shape, .cursor_blink, .blink_interval, .unfocused_hollow, .history, .scroll_multiplier, .copy_on_select,
};
const mux_fields = [_]Field{
    .show_tab_bar, .split_gap, .title, .dynamic_title, .live_reload, .save_session,
};
const module_fields = [_]Field{
    .mod_links,
    .mod_hints,
    .mod_search,
    .mod_vi_mode,
    .mod_command_palette,
    .mod_mux,
    .mod_shell_integration,
    .mod_notifications,
    .mod_paste_guard,
    .mod_graphics,
    .mod_boxdraw,
    .mod_color_emoji,
    .mod_primary_selection,
    .mod_fractional_scale,
    .mod_ime,
    .mod_kitty_keyboard,
};

fn fieldsForCategory(cat: Category) []const Field {
    return switch (cat) {
        .appearance => &appearance_fields,
        .font => &font_fields,
        .cursor_scroll => &cursor_fields,
        .mux_ui => &mux_fields,
        .modules => &module_fields,
    };
}

fn fieldLabel(f: Field) []const u8 {
    return switch (f) {
        .theme => "Theme / Scheme",
        .opacity => "Opacity",
        .opacity_cells => "Opacity on Cells",
        .blur => "Background Blur",
        .pad_x => "Padding X (px)",
        .pad_y => "Padding Y (px)",
        .dynamic_padding => "Dynamic Padding",
        .gamma_blending => "Gamma Blending",
        .font_family => "Font Family",
        .font_size => "Font Size (pt)",
        .antialias => "Antialias",
        .hinting => "Hinting",
        .thickness => "Stroke Thickness",
        .contrast => "Text Contrast",
        .ligatures => "Ligatures",
        .offset_x => "Cell Offset X",
        .offset_y => "Cell Offset Y",
        .cursor_shape => "Cursor Shape",
        .cursor_blink => "Cursor Blinking",
        .blink_interval => "Blink Interval (ms)",
        .unfocused_hollow => "Unfocused Hollow",
        .history => "Scrollback History",
        .scroll_multiplier => "Scroll Multiplier",
        .copy_on_select => "Copy on Select",
        .show_tab_bar => "Show Tab Bar",
        .split_gap => "Split Gap (px)",
        .title => "Window Title",
        .dynamic_title => "Dynamic Title",
        .live_reload => "Live Config Reload",
        .save_session => "Auto Save Session",
        .mod_links => "Links (OSC 8/URL)",
        .mod_hints => "Hints / QuickSelect",
        .mod_search => "History Search",
        .mod_vi_mode => "Vi Mode",
        .mod_command_palette => "Command Palette",
        .mod_mux => "Tabs & Splits (Mux)",
        .mod_shell_integration => "Shell Integration",
        .mod_notifications => "Notifications",
        .mod_paste_guard => "Paste Guard",
        .mod_graphics => "Graphics (Kitty/Sixel)",
        .mod_boxdraw => "Box Drawing",
        .mod_color_emoji => "Color Emoji",
        .mod_primary_selection => "Primary Selection",
        .mod_fractional_scale => "Fractional Scale",
        .mod_ime => "IME Input",
        .mod_kitty_keyboard => "Kitty Keyboard",
    };
}

fn fieldKind(f: Field) render.ConfigEditorRowKind {
    return switch (f) {
        .opacity_cells,
        .blur,
        .dynamic_padding,
        .gamma_blending,
        .ligatures,
        .cursor_blink,
        .unfocused_hollow,
        .copy_on_select,
        .dynamic_title,
        .live_reload,
        .save_session,
        .mod_links,
        .mod_hints,
        .mod_search,
        .mod_vi_mode,
        .mod_command_palette,
        .mod_mux,
        .mod_shell_integration,
        .mod_notifications,
        .mod_paste_guard,
        .mod_graphics,
        .mod_boxdraw,
        .mod_color_emoji,
        .mod_primary_selection,
        .mod_fractional_scale,
        .mod_ime,
        .mod_kitty_keyboard,
        => .toggle,
        .theme, .antialias, .hinting, .cursor_shape, .show_tab_bar => .choice,
        .opacity,
        .pad_x,
        .pad_y,
        .font_size,
        .thickness,
        .contrast,
        .offset_x,
        .offset_y,
        .blink_interval,
        .history,
        .scroll_multiplier,
        .split_gap,
        => .number,
        .font_family, .title => .text,
    };
}

fn f32Diff(a: f32, b: f32) bool {
    return @abs(a - b) > 0.0005;
}

pub const Snapshot = struct {
    // Appearance
    theme_name: std.ArrayList(u8) = .empty,
    opacity: f32 = 1.0,
    opacity_cells: bool = false,
    blur: bool = false,
    pad_x: i32 = 0,
    pad_y: i32 = 0,
    dynamic_padding: bool = false,
    gamma_blending: bool = false,
    // Font
    font_family: std.ArrayList(u8) = .empty,
    font_size: f32 = 11.25,
    antialias: config.FontAntialias = .grayscale,
    hinting: config.FontHinting = .full,
    thickness: f32 = 0.0,
    contrast: f32 = 1.0,
    ligatures: bool = true,
    offset_x: i32 = 0,
    offset_y: i32 = 0,
    // Cursor & Scroll
    cursor_shape: core.terminal.CursorShape = .block,
    cursor_blink: bool = false,
    blink_interval: u32 = 750,
    unfocused_hollow: bool = true,
    history: usize = 10_000,
    scroll_multiplier: i32 = 3,
    copy_on_select: bool = false,
    // Mux & UI
    show_tab_bar: config.modules.TabBarVisibility = .auto,
    split_gap: i32 = 2,
    title: std.ArrayList(u8) = .empty,
    dynamic_title: bool = true,
    live_reload: bool = true,
    save_session: bool = false,
    // Modules
    mod_links: bool = true,
    mod_hints: bool = true,
    mod_search: bool = true,
    mod_vi_mode: bool = true,
    mod_command_palette: bool = true,
    mod_mux: bool = true,
    mod_shell_integration: bool = true,
    mod_notifications: bool = true,
    mod_paste_guard: bool = true,
    mod_graphics: bool = true,
    mod_boxdraw: bool = true,
    mod_color_emoji: bool = true,
    mod_primary_selection: bool = true,
    mod_fractional_scale: bool = true,
    mod_ime: bool = true,
    mod_kitty_keyboard: bool = true,

    pub fn deinit(s: *Snapshot, gpa: Allocator) void {
        s.theme_name.deinit(gpa);
        s.font_family.deinit(gpa);
        s.title.deinit(gpa);
    }

    pub fn copyFrom(dst: *Snapshot, gpa: Allocator, src: *const Snapshot) Allocator.Error!void {
        dst.theme_name.clearRetainingCapacity();
        try dst.theme_name.appendSlice(gpa, src.theme_name.items);
        dst.font_family.clearRetainingCapacity();
        try dst.font_family.appendSlice(gpa, src.font_family.items);
        dst.title.clearRetainingCapacity();
        try dst.title.appendSlice(gpa, src.title.items);

        dst.opacity = src.opacity;
        dst.opacity_cells = src.opacity_cells;
        dst.blur = src.blur;
        dst.pad_x = src.pad_x;
        dst.pad_y = src.pad_y;
        dst.dynamic_padding = src.dynamic_padding;
        dst.gamma_blending = src.gamma_blending;
        dst.font_size = src.font_size;
        dst.antialias = src.antialias;
        dst.hinting = src.hinting;
        dst.thickness = src.thickness;
        dst.contrast = src.contrast;
        dst.ligatures = src.ligatures;
        dst.offset_x = src.offset_x;
        dst.offset_y = src.offset_y;
        dst.cursor_shape = src.cursor_shape;
        dst.cursor_blink = src.cursor_blink;
        dst.blink_interval = src.blink_interval;
        dst.unfocused_hollow = src.unfocused_hollow;
        dst.history = src.history;
        dst.scroll_multiplier = src.scroll_multiplier;
        dst.copy_on_select = src.copy_on_select;
        dst.show_tab_bar = src.show_tab_bar;
        dst.split_gap = src.split_gap;
        dst.dynamic_title = src.dynamic_title;
        dst.live_reload = src.live_reload;
        dst.save_session = src.save_session;
        dst.mod_links = src.mod_links;
        dst.mod_hints = src.mod_hints;
        dst.mod_search = src.mod_search;
        dst.mod_vi_mode = src.mod_vi_mode;
        dst.mod_command_palette = src.mod_command_palette;
        dst.mod_mux = src.mod_mux;
        dst.mod_shell_integration = src.mod_shell_integration;
        dst.mod_notifications = src.mod_notifications;
        dst.mod_paste_guard = src.mod_paste_guard;
        dst.mod_graphics = src.mod_graphics;
        dst.mod_boxdraw = src.mod_boxdraw;
        dst.mod_color_emoji = src.mod_color_emoji;
        dst.mod_primary_selection = src.mod_primary_selection;
        dst.mod_fractional_scale = src.mod_fractional_scale;
        dst.mod_ime = src.mod_ime;
        dst.mod_kitty_keyboard = src.mod_kitty_keyboard;
    }

    pub fn loadFromConfig(dst: *Snapshot, gpa: Allocator, cfg: *const config.Config, cur_theme: []const u8) Allocator.Error!void {
        dst.theme_name.clearRetainingCapacity();
        try dst.theme_name.appendSlice(gpa, cur_theme);
        dst.font_family.clearRetainingCapacity();
        try dst.font_family.appendSlice(gpa, cfg.font_family);
        dst.title.clearRetainingCapacity();
        try dst.title.appendSlice(gpa, cfg.title);

        dst.opacity = cfg.opacity;
        dst.opacity_cells = cfg.opacity_cells;
        dst.blur = cfg.blur;
        dst.pad_x = cfg.pad_x;
        dst.pad_y = cfg.pad_y;
        dst.dynamic_padding = cfg.dynamic_padding;
        dst.gamma_blending = cfg.modules.renderer.gamma_blending;
        dst.font_size = cfg.font_size;
        dst.antialias = cfg.font_antialias;
        dst.hinting = cfg.font_hinting;
        dst.thickness = cfg.font_thickness;
        dst.contrast = cfg.font_contrast;
        dst.ligatures = cfg.modules.ligatures.enabled;
        dst.offset_x = cfg.font_offset_x;
        dst.offset_y = cfg.font_offset_y;
        dst.cursor_shape = cfg.cursor.shape;
        dst.cursor_blink = cfg.cursor.blink;
        dst.blink_interval = cfg.blink_interval;
        dst.unfocused_hollow = cfg.unfocused_hollow;
        dst.history = cfg.history;
        dst.scroll_multiplier = cfg.scroll_multiplier;
        dst.copy_on_select = cfg.copy_on_select;
        dst.show_tab_bar = cfg.modules.mux.show_tab_bar;
        dst.split_gap = cfg.modules.mux.split_gap;
        dst.dynamic_title = cfg.dynamic_title;
        dst.live_reload = cfg.live_reload;
        dst.save_session = cfg.save_session;
        dst.mod_links = cfg.modules.links.enabled;
        dst.mod_hints = cfg.modules.hints.enabled;
        dst.mod_search = cfg.modules.search.enabled;
        dst.mod_vi_mode = cfg.modules.vi_mode.enabled;
        dst.mod_command_palette = cfg.modules.command_palette.enabled;
        dst.mod_mux = cfg.modules.mux.enabled;
        dst.mod_shell_integration = cfg.modules.shell_integration.enabled;
        dst.mod_notifications = cfg.modules.notifications.enabled;
        dst.mod_paste_guard = cfg.modules.paste_guard.enabled;
        dst.mod_graphics = cfg.modules.graphics.enabled;
        dst.mod_boxdraw = cfg.modules.boxdraw.enabled;
        dst.mod_color_emoji = cfg.modules.color_emoji.enabled;
        dst.mod_primary_selection = cfg.modules.primary_selection.enabled;
        dst.mod_fractional_scale = cfg.modules.fractional_scale.enabled;
        dst.mod_ime = cfg.modules.ime.enabled;
        dst.mod_kitty_keyboard = cfg.modules.kitty_keyboard.enabled;
    }

    pub fn fieldModified(a: *const Snapshot, b: *const Snapshot, f: Field) bool {
        return switch (f) {
            .theme => !std.mem.eql(u8, a.theme_name.items, b.theme_name.items),
            .opacity => f32Diff(a.opacity, b.opacity),
            .opacity_cells => a.opacity_cells != b.opacity_cells,
            .blur => a.blur != b.blur,
            .pad_x => a.pad_x != b.pad_x,
            .pad_y => a.pad_y != b.pad_y,
            .dynamic_padding => a.dynamic_padding != b.dynamic_padding,
            .gamma_blending => a.gamma_blending != b.gamma_blending,
            .font_family => !std.mem.eql(u8, a.font_family.items, b.font_family.items),
            .font_size => f32Diff(a.font_size, b.font_size),
            .antialias => a.antialias != b.antialias,
            .hinting => a.hinting != b.hinting,
            .thickness => f32Diff(a.thickness, b.thickness),
            .contrast => f32Diff(a.contrast, b.contrast),
            .ligatures => a.ligatures != b.ligatures,
            .offset_x => a.offset_x != b.offset_x,
            .offset_y => a.offset_y != b.offset_y,
            .cursor_shape => a.cursor_shape != b.cursor_shape,
            .cursor_blink => a.cursor_blink != b.cursor_blink,
            .blink_interval => a.blink_interval != b.blink_interval,
            .unfocused_hollow => a.unfocused_hollow != b.unfocused_hollow,
            .history => a.history != b.history,
            .scroll_multiplier => a.scroll_multiplier != b.scroll_multiplier,
            .copy_on_select => a.copy_on_select != b.copy_on_select,
            .show_tab_bar => a.show_tab_bar != b.show_tab_bar,
            .split_gap => a.split_gap != b.split_gap,
            .title => !std.mem.eql(u8, a.title.items, b.title.items),
            .dynamic_title => a.dynamic_title != b.dynamic_title,
            .live_reload => a.live_reload != b.live_reload,
            .save_session => a.save_session != b.save_session,
            .mod_links => a.mod_links != b.mod_links,
            .mod_hints => a.mod_hints != b.mod_hints,
            .mod_search => a.mod_search != b.mod_search,
            .mod_vi_mode => a.mod_vi_mode != b.mod_vi_mode,
            .mod_command_palette => a.mod_command_palette != b.mod_command_palette,
            .mod_mux => a.mod_mux != b.mod_mux,
            .mod_shell_integration => a.mod_shell_integration != b.mod_shell_integration,
            .mod_notifications => a.mod_notifications != b.mod_notifications,
            .mod_paste_guard => a.mod_paste_guard != b.mod_paste_guard,
            .mod_graphics => a.mod_graphics != b.mod_graphics,
            .mod_boxdraw => a.mod_boxdraw != b.mod_boxdraw,
            .mod_color_emoji => a.mod_color_emoji != b.mod_color_emoji,
            .mod_primary_selection => a.mod_primary_selection != b.mod_primary_selection,
            .mod_fractional_scale => a.mod_fractional_scale != b.mod_fractional_scale,
            .mod_ime => a.mod_ime != b.mod_ime,
            .mod_kitty_keyboard => a.mod_kitty_keyboard != b.mod_kitty_keyboard,
        };
    }

    pub fn revertField(dst: *Snapshot, gpa: Allocator, orig: *const Snapshot, f: Field) void {
        switch (f) {
            .theme => {
                dst.theme_name.clearRetainingCapacity();
                dst.theme_name.appendSlice(gpa, orig.theme_name.items) catch {};
            },
            .opacity => dst.opacity = orig.opacity,
            .opacity_cells => dst.opacity_cells = orig.opacity_cells,
            .blur => dst.blur = orig.blur,
            .pad_x => dst.pad_x = orig.pad_x,
            .pad_y => dst.pad_y = orig.pad_y,
            .dynamic_padding => dst.dynamic_padding = orig.dynamic_padding,
            .gamma_blending => dst.gamma_blending = orig.gamma_blending,
            .font_family => {
                dst.font_family.clearRetainingCapacity();
                dst.font_family.appendSlice(gpa, orig.font_family.items) catch {};
            },
            .font_size => dst.font_size = orig.font_size,
            .antialias => dst.antialias = orig.antialias,
            .hinting => dst.hinting = orig.hinting,
            .thickness => dst.thickness = orig.thickness,
            .contrast => dst.contrast = orig.contrast,
            .ligatures => dst.ligatures = orig.ligatures,
            .offset_x => dst.offset_x = orig.offset_x,
            .offset_y => dst.offset_y = orig.offset_y,
            .cursor_shape => dst.cursor_shape = orig.cursor_shape,
            .cursor_blink => dst.cursor_blink = orig.cursor_blink,
            .blink_interval => dst.blink_interval = orig.blink_interval,
            .unfocused_hollow => dst.unfocused_hollow = orig.unfocused_hollow,
            .history => dst.history = orig.history,
            .scroll_multiplier => dst.scroll_multiplier = orig.scroll_multiplier,
            .copy_on_select => dst.copy_on_select = orig.copy_on_select,
            .show_tab_bar => dst.show_tab_bar = orig.show_tab_bar,
            .split_gap => dst.split_gap = orig.split_gap,
            .title => {
                dst.title.clearRetainingCapacity();
                dst.title.appendSlice(gpa, orig.title.items) catch {};
            },
            .dynamic_title => dst.dynamic_title = orig.dynamic_title,
            .live_reload => dst.live_reload = orig.live_reload,
            .save_session => dst.save_session = orig.save_session,
            .mod_links => dst.mod_links = orig.mod_links,
            .mod_hints => dst.mod_hints = orig.mod_hints,
            .mod_search => dst.mod_search = orig.mod_search,
            .mod_vi_mode => dst.mod_vi_mode = orig.mod_vi_mode,
            .mod_command_palette => dst.mod_command_palette = orig.mod_command_palette,
            .mod_mux => dst.mod_mux = orig.mod_mux,
            .mod_shell_integration => dst.mod_shell_integration = orig.mod_shell_integration,
            .mod_notifications => dst.mod_notifications = orig.mod_notifications,
            .mod_paste_guard => dst.mod_paste_guard = orig.mod_paste_guard,
            .mod_graphics => dst.mod_graphics = orig.mod_graphics,
            .mod_boxdraw => dst.mod_boxdraw = orig.mod_boxdraw,
            .mod_color_emoji => dst.mod_color_emoji = orig.mod_color_emoji,
            .mod_primary_selection => dst.mod_primary_selection = orig.mod_primary_selection,
            .mod_fractional_scale => dst.mod_fractional_scale = orig.mod_fractional_scale,
            .mod_ime => dst.mod_ime = orig.mod_ime,
            .mod_kitty_keyboard => dst.mod_kitty_keyboard = orig.mod_kitty_keyboard,
        }
    }
};

fn boolPtr(s: *Snapshot, f: Field) ?*bool {
    return switch (f) {
        .opacity_cells => &s.opacity_cells,
        .blur => &s.blur,
        .dynamic_padding => &s.dynamic_padding,
        .gamma_blending => &s.gamma_blending,
        .ligatures => &s.ligatures,
        .cursor_blink => &s.cursor_blink,
        .unfocused_hollow => &s.unfocused_hollow,
        .copy_on_select => &s.copy_on_select,
        .dynamic_title => &s.dynamic_title,
        .live_reload => &s.live_reload,
        .save_session => &s.save_session,
        .mod_links => &s.mod_links,
        .mod_hints => &s.mod_hints,
        .mod_search => &s.mod_search,
        .mod_vi_mode => &s.mod_vi_mode,
        .mod_command_palette => &s.mod_command_palette,
        .mod_mux => &s.mod_mux,
        .mod_shell_integration => &s.mod_shell_integration,
        .mod_notifications => &s.mod_notifications,
        .mod_paste_guard => &s.mod_paste_guard,
        .mod_graphics => &s.mod_graphics,
        .mod_boxdraw => &s.mod_boxdraw,
        .mod_color_emoji => &s.mod_color_emoji,
        .mod_primary_selection => &s.mod_primary_selection,
        .mod_fractional_scale => &s.mod_fractional_scale,
        .mod_ime => &s.mod_ime,
        .mod_kitty_keyboard => &s.mod_kitty_keyboard,
        else => null,
    };
}

fn parseBoolStr(s: []const u8) ?bool {
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "on") or std.mem.eql(u8, s, "1")) return true;
    if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "off") or std.mem.eql(u8, s, "0")) return false;
    return null;
}

pub const Editor = struct {
    active: bool = false,
    category: Category = .appearance,
    selected: usize = 0,
    scroll_top: usize = 0,
    original: Snapshot = .{},
    draft: Snapshot = .{},
    theme_choices: std.ArrayList([]u8) = .empty,
    editing_text: bool = false,
    edit_buf: std.ArrayList(u8) = .empty,
    status_buf: [256]u8 = undefined,
    status_len: usize = 0,
    status_ok: bool = false,
    status_error: bool = false,
    row_buf: [10]render.ConfigEditorRow = undefined,
    val_bufs: [10][64]u8 = undefined,
    gen: u64 = 0,

    pub fn deinit(e: *Editor, gpa: Allocator) void {
        e.clearThemes(gpa);
        e.theme_choices.deinit(gpa);
        e.edit_buf.deinit(gpa);
        e.original.deinit(gpa);
        e.draft.deinit(gpa);
    }

    fn clearThemes(e: *Editor, gpa: Allocator) void {
        for (e.theme_choices.items) |t| gpa.free(t);
        e.theme_choices.clearRetainingCapacity();
    }

    pub fn open(e: *Editor, gpa: Allocator, cfg: *const config.Config, cur_theme: []const u8, theme_names: []const []const u8) void {
        e.clearThemes(gpa);
        for ([_][]const u8{ "dark", "light" }) |base| {
            if (gpa.dupe(u8, base)) |d| e.theme_choices.append(gpa, d) catch gpa.free(d) else |_| {}
        }
        for (theme_names) |name| {
            var dup_found = false;
            for (e.theme_choices.items) |existing| {
                if (std.mem.eql(u8, existing, name)) {
                    dup_found = true;
                    break;
                }
            }
            if (!dup_found) {
                if (gpa.dupe(u8, name)) |d| e.theme_choices.append(gpa, d) catch gpa.free(d) else |_| {}
            }
        }
        e.original.loadFromConfig(gpa, cfg, cur_theme) catch return;
        e.draft.copyFrom(gpa, &e.original) catch return;
        e.active = true;
        e.category = .appearance;
        e.selected = 0;
        e.scroll_top = 0;
        e.editing_text = false;
        e.edit_buf.clearRetainingCapacity();
        e.clearStatus();
        e.gen +%= 1;
    }

    pub fn close(e: *Editor) void {
        if (!e.active) return;
        e.active = false;
        e.editing_text = false;
        e.edit_buf.clearRetainingCapacity();
        e.gen +%= 1;
    }

    pub fn statusText(e: *const Editor) []const u8 {
        return e.status_buf[0..e.status_len];
    }

    pub fn clearStatus(e: *Editor) void {
        e.status_len = 0;
        e.status_ok = false;
        e.status_error = false;
    }

    pub fn setStatus(e: *Editor, msg: []const u8, ok: bool, is_err: bool) void {
        const n = @min(msg.len, e.status_buf.len);
        @memcpy(e.status_buf[0..n], msg[0..n]);
        e.status_len = n;
        e.status_ok = ok;
        e.status_error = is_err;
        e.gen +%= 1;
    }

    pub fn dirtyCount(e: *const Editor) usize {
        var n: usize = 0;
        for (std.meta.tags(Field)) |field| {
            if (e.draft.fieldModified(&e.original, field)) n += 1;
        }
        return n;
    }

    pub fn commitSaved(e: *Editor, gpa: Allocator) void {
        e.original.copyFrom(gpa, &e.draft) catch {};
        e.gen +%= 1;
    }

    pub fn revertAll(e: *Editor, gpa: Allocator) void {
        e.draft.copyFrom(gpa, &e.original) catch {};
        e.editing_text = false;
        e.edit_buf.clearRetainingCapacity();
        e.setStatus("Reverted all changes", false, false);
    }

    pub fn revertSelected(e: *Editor, gpa: Allocator) bool {
        const fields = fieldsForCategory(e.category);
        if (e.selected >= fields.len) return false;
        const f = fields[e.selected];
        if (!e.draft.fieldModified(&e.original, f)) return false;
        e.draft.revertField(gpa, &e.original, f);
        e.setStatus("Reverted field", false, false);
        return true;
    }

    pub fn switchCategory(e: *Editor, cat: Category) void {
        e.category = cat;
        e.selected = 0;
        e.scroll_top = 0;
        e.editing_text = false;
        e.edit_buf.clearRetainingCapacity();
        e.gen +%= 1;
    }

    fn ensureVisible(e: *Editor, vis_rows: usize) void {
        const vr = @max(1, vis_rows);
        if (e.selected < e.scroll_top) {
            e.scroll_top = e.selected;
        } else if (e.selected >= e.scroll_top + vr) {
            e.scroll_top = e.selected - vr + 1;
        }
    }

    fn selectedField(e: *const Editor) ?Field {
        const fields = fieldsForCategory(e.category);
        return if (e.selected < fields.len) fields[e.selected] else null;
    }

    fn adjustField(e: *Editor, gpa: Allocator, f: Field, dir: i32, big: bool) bool {
        if (boolPtr(&e.draft, f)) |bp| {
            bp.* = !bp.*;
            return true;
        }
        switch (f) {
            .theme => {
                if (e.theme_choices.items.len == 0) return false;
                var cur: usize = 0;
                for (e.theme_choices.items, 0..) |t, i| {
                    if (std.mem.eql(u8, t, e.draft.theme_name.items)) {
                        cur = i;
                        break;
                    }
                }
                const n: i32 = @intCast(e.theme_choices.items.len);
                const next: usize = @intCast(@mod(@as(i32, @intCast(cur)) + dir, n));
                e.draft.theme_name.clearRetainingCapacity();
                e.draft.theme_name.appendSlice(gpa, e.theme_choices.items[next]) catch return false;
                return true;
            },
            .antialias => {
                const n: i32 = 3;
                const next: usize = @intCast(@mod(@as(i32, @intCast(@intFromEnum(e.draft.antialias))) + dir, n));
                e.draft.antialias = @enumFromInt(next);
                return true;
            },
            .hinting => {
                const n: i32 = 4;
                const next: usize = @intCast(@mod(@as(i32, @intCast(@intFromEnum(e.draft.hinting))) + dir, n));
                e.draft.hinting = @enumFromInt(next);
                return true;
            },
            .cursor_shape => {
                const n: i32 = 3;
                const next: usize = @intCast(@mod(@as(i32, @intCast(@intFromEnum(e.draft.cursor_shape))) + dir, n));
                e.draft.cursor_shape = @enumFromInt(next);
                return true;
            },
            .show_tab_bar => {
                const n: i32 = 3;
                const next: usize = @intCast(@mod(@as(i32, @intCast(@intFromEnum(e.draft.show_tab_bar))) + dir, n));
                e.draft.show_tab_bar = @enumFromInt(next);
                return true;
            },
            .opacity => {
                const step: f32 = if (big) 0.10 else 0.05;
                e.draft.opacity = std.math.clamp(e.draft.opacity + step * @as(f32, @floatFromInt(dir)), 0.10, 1.0);
                return true;
            },
            .pad_x => {
                const step: i32 = if (big) 8 else 2;
                e.draft.pad_x = std.math.clamp(e.draft.pad_x + step * dir, 0, 500);
                return true;
            },
            .pad_y => {
                const step: i32 = if (big) 8 else 2;
                e.draft.pad_y = std.math.clamp(e.draft.pad_y + step * dir, 0, 500);
                return true;
            },
            .font_size => {
                const step: f32 = if (big) 2.0 else 0.5;
                e.draft.font_size = std.math.clamp(e.draft.font_size + step * @as(f32, @floatFromInt(dir)), 6.0, 96.0);
                return true;
            },
            .thickness => {
                const step: f32 = if (big) 0.25 else 0.05;
                e.draft.thickness = std.math.clamp(e.draft.thickness + step * @as(f32, @floatFromInt(dir)), -1.0, 2.0);
                return true;
            },
            .contrast => {
                const step: f32 = if (big) 0.5 else 0.1;
                e.draft.contrast = std.math.clamp(e.draft.contrast + step * @as(f32, @floatFromInt(dir)), 0.1, 4.0);
                return true;
            },
            .offset_x => {
                const step: i32 = if (big) 4 else 1;
                e.draft.offset_x = std.math.clamp(e.draft.offset_x + step * dir, -64, 64);
                return true;
            },
            .offset_y => {
                const step: i32 = if (big) 4 else 1;
                e.draft.offset_y = std.math.clamp(e.draft.offset_y + step * dir, -64, 64);
                return true;
            },
            .blink_interval => {
                const step: i32 = if (big) 250 else 50;
                const next = std.math.clamp(@as(i32, @intCast(e.draft.blink_interval)) + step * dir, 10, 60_000);
                e.draft.blink_interval = @intCast(next);
                return true;
            },
            .history => {
                const step: i64 = if (big) 5000 else 1000;
                const next = std.math.clamp(@as(i64, @intCast(e.draft.history)) + step * dir, 0, 1_000_000);
                e.draft.history = @intCast(next);
                return true;
            },
            .scroll_multiplier => {
                const step: i32 = if (big) 3 else 1;
                e.draft.scroll_multiplier = std.math.clamp(e.draft.scroll_multiplier + step * dir, 0, 1000);
                return true;
            },
            .split_gap => {
                const step: i32 = if (big) 4 else 1;
                e.draft.split_gap = std.math.clamp(e.draft.split_gap + step * dir, 0, 24);
                return true;
            },
            else => return false,
        }
    }

    fn formatFieldValue(e: *const Editor, f: Field, buf: []u8) []const u8 {
        if (boolPtr(@constCast(&e.draft), f)) |bp| return if (bp.*) "ON" else "OFF";
        return switch (f) {
            .theme => e.draft.theme_name.items,
            .opacity => std.fmt.bufPrint(buf, "{d:.2}", .{e.draft.opacity}) catch "1.00",
            .pad_x => std.fmt.bufPrint(buf, "{d}", .{e.draft.pad_x}) catch "0",
            .pad_y => std.fmt.bufPrint(buf, "{d}", .{e.draft.pad_y}) catch "0",
            .font_family => e.draft.font_family.items,
            .font_size => std.fmt.bufPrint(buf, "{d:.2}", .{e.draft.font_size}) catch "11.25",
            .antialias => @tagName(e.draft.antialias),
            .hinting => @tagName(e.draft.hinting),
            .thickness => std.fmt.bufPrint(buf, "{d:.2}", .{e.draft.thickness}) catch "0.00",
            .contrast => std.fmt.bufPrint(buf, "{d:.2}", .{e.draft.contrast}) catch "1.00",
            .offset_x => std.fmt.bufPrint(buf, "{d}", .{e.draft.offset_x}) catch "0",
            .offset_y => std.fmt.bufPrint(buf, "{d}", .{e.draft.offset_y}) catch "0",
            .cursor_shape => switch (e.draft.cursor_shape) {
                .block => "Block",
                .beam => "Beam",
                .underline => "Underline",
            },
            .blink_interval => std.fmt.bufPrint(buf, "{d}", .{e.draft.blink_interval}) catch "750",
            .history => std.fmt.bufPrint(buf, "{d}", .{e.draft.history}) catch "10000",
            .scroll_multiplier => std.fmt.bufPrint(buf, "{d}", .{e.draft.scroll_multiplier}) catch "3",
            .show_tab_bar => @tagName(e.draft.show_tab_bar),
            .split_gap => std.fmt.bufPrint(buf, "{d}", .{e.draft.split_gap}) catch "2",
            .title => e.draft.title.items,
            else => "",
        };
    }

    fn beginInlineEdit(e: *Editor, gpa: Allocator, f: Field) void {
        var tmp: [64]u8 = undefined;
        const cur = e.formatFieldValue(f, &tmp);
        e.edit_buf.clearRetainingCapacity();
        e.edit_buf.appendSlice(gpa, cur) catch {};
        e.editing_text = true;
        e.clearStatus();
        e.gen +%= 1;
    }

    fn commitInlineEdit(e: *Editor, gpa: Allocator, f: Field) bool {
        const s = std.mem.trim(u8, e.edit_buf.items, " \t");
        switch (f) {
            .font_family => {
                if (s.len == 0) {
                    e.setStatus("font.normal.family must not be empty", false, true);
                    return false;
                }
                e.draft.font_family.clearRetainingCapacity();
                e.draft.font_family.appendSlice(gpa, s) catch return false;
            },
            .title => {
                e.draft.title.clearRetainingCapacity();
                e.draft.title.appendSlice(gpa, e.edit_buf.items) catch return false;
            },
            .opacity => {
                const v = std.fmt.parseFloat(f32, s) catch {
                    e.setStatus("opacity must be a number (0.0..1.0)", false, true);
                    return false;
                };
                if (std.math.isNan(v) or v < 0.0 or v > 1.0) {
                    e.setStatus("opacity must be in range 0.0..1.0", false, true);
                    return false;
                }
                e.draft.opacity = v;
            },
            .pad_x => {
                const v = std.fmt.parseInt(i32, s, 10) catch {
                    e.setStatus("padding.x must be an integer (0..500)", false, true);
                    return false;
                };
                if (v < 0 or v > 500) {
                    e.setStatus("padding.x must be in range 0..500", false, true);
                    return false;
                }
                e.draft.pad_x = v;
            },
            .pad_y => {
                const v = std.fmt.parseInt(i32, s, 10) catch {
                    e.setStatus("padding.y must be an integer (0..500)", false, true);
                    return false;
                };
                if (v < 0 or v > 500) {
                    e.setStatus("padding.y must be in range 0..500", false, true);
                    return false;
                }
                e.draft.pad_y = v;
            },
            .font_size => {
                const v = std.fmt.parseFloat(f32, s) catch {
                    e.setStatus("font.size must be a number (1..200)", false, true);
                    return false;
                };
                if (std.math.isNan(v) or v < 1.0 or v > 200.0) {
                    e.setStatus("font.size must be in range 1..200", false, true);
                    return false;
                }
                e.draft.font_size = v;
            },
            .thickness => {
                const v = std.fmt.parseFloat(f32, s) catch {
                    e.setStatus("font.thickness must be a number (-1.0..2.0)", false, true);
                    return false;
                };
                if (std.math.isNan(v) or v < -1.0 or v > 2.0) {
                    e.setStatus("font.thickness must be in range -1.0..2.0", false, true);
                    return false;
                }
                e.draft.thickness = v;
            },
            .contrast => {
                const v = std.fmt.parseFloat(f32, s) catch {
                    e.setStatus("font.contrast must be a number (0.1..4.0)", false, true);
                    return false;
                };
                if (std.math.isNan(v) or v < 0.1 or v > 4.0) {
                    e.setStatus("font.contrast must be in range 0.1..4.0", false, true);
                    return false;
                }
                e.draft.contrast = v;
            },
            .offset_x => {
                const v = std.fmt.parseInt(i32, s, 10) catch {
                    e.setStatus("font.offset.x must be an integer (-64..64)", false, true);
                    return false;
                };
                if (v < -64 or v > 64) {
                    e.setStatus("font.offset.x must be in range -64..64", false, true);
                    return false;
                }
                e.draft.offset_x = v;
            },
            .offset_y => {
                const v = std.fmt.parseInt(i32, s, 10) catch {
                    e.setStatus("font.offset.y must be an integer (-64..64)", false, true);
                    return false;
                };
                if (v < -64 or v > 64) {
                    e.setStatus("font.offset.y must be in range -64..64", false, true);
                    return false;
                }
                e.draft.offset_y = v;
            },
            .blink_interval => {
                const v = std.fmt.parseInt(u32, s, 10) catch {
                    e.setStatus("blink_interval must be an integer (10..60000)", false, true);
                    return false;
                };
                if (v < 10 or v > 60_000) {
                    e.setStatus("blink_interval must be in range 10..60000", false, true);
                    return false;
                }
                e.draft.blink_interval = v;
            },
            .history => {
                const v = std.fmt.parseInt(usize, s, 10) catch {
                    e.setStatus("scrolling.history must be an integer (0..1000000)", false, true);
                    return false;
                };
                if (v > 1_000_000) {
                    e.setStatus("scrolling.history must be in range 0..1000000", false, true);
                    return false;
                }
                e.draft.history = v;
            },
            .scroll_multiplier => {
                const v = std.fmt.parseInt(i32, s, 10) catch {
                    e.setStatus("scrolling.multiplier must be an integer (0..1000)", false, true);
                    return false;
                };
                if (v < 0 or v > 1000) {
                    e.setStatus("scrolling.multiplier must be in range 0..1000", false, true);
                    return false;
                }
                e.draft.scroll_multiplier = v;
            },
            .split_gap => {
                const v = std.fmt.parseInt(i32, s, 10) catch {
                    e.setStatus("modules.mux.split_gap must be an integer (0..24)", false, true);
                    return false;
                };
                if (v < 0 or v > 24) {
                    e.setStatus("modules.mux.split_gap must be in range 0..24", false, true);
                    return false;
                }
                e.draft.split_gap = v;
            },
            else => return false,
        }
        e.editing_text = false;
        e.edit_buf.clearRetainingCapacity();
        e.clearStatus();
        e.gen +%= 1;
        return true;
    }

    pub fn setFieldByKey(e: *Editor, gpa: Allocator, key: []const u8, val: []const u8) !void {
        if (std.mem.eql(u8, key, "colors.theme") or std.mem.eql(u8, key, "colors.scheme")) {
            if (val.len == 0) return error.InvalidValue;
            e.draft.theme_name.clearRetainingCapacity();
            try e.draft.theme_name.appendSlice(gpa, val);
        } else if (std.mem.eql(u8, key, "window.opacity")) {
            const v = std.fmt.parseFloat(f32, val) catch return error.InvalidValue;
            if (std.math.isNan(v) or v < 0.0 or v > 1.0) return error.InvalidValue;
            e.draft.opacity = v;
        } else if (std.mem.eql(u8, key, "window.opacity_cells")) {
            e.draft.opacity_cells = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "window.blur")) {
            e.draft.blur = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "window.padding.x")) {
            const v = std.fmt.parseInt(i32, val, 10) catch return error.InvalidValue;
            if (v < 0 or v > 500) return error.InvalidValue;
            e.draft.pad_x = v;
        } else if (std.mem.eql(u8, key, "window.padding.y")) {
            const v = std.fmt.parseInt(i32, val, 10) catch return error.InvalidValue;
            if (v < 0 or v > 500) return error.InvalidValue;
            e.draft.pad_y = v;
        } else if (std.mem.eql(u8, key, "window.dynamic_padding")) {
            e.draft.dynamic_padding = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "window.gamma_blending")) {
            e.draft.gamma_blending = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "window.title")) {
            e.draft.title.clearRetainingCapacity();
            try e.draft.title.appendSlice(gpa, val);
        } else if (std.mem.eql(u8, key, "window.dynamic_title")) {
            e.draft.dynamic_title = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "font.normal.family")) {
            if (val.len == 0) return error.InvalidValue;
            e.draft.font_family.clearRetainingCapacity();
            try e.draft.font_family.appendSlice(gpa, val);
        } else if (std.mem.eql(u8, key, "font.size")) {
            const v = std.fmt.parseFloat(f32, val) catch return error.InvalidValue;
            if (std.math.isNan(v) or v < 1.0 or v > 200.0) return error.InvalidValue;
            e.draft.font_size = v;
        } else if (std.mem.eql(u8, key, "font.antialias")) {
            e.draft.antialias = std.meta.stringToEnum(config.FontAntialias, val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "font.hinting")) {
            e.draft.hinting = std.meta.stringToEnum(config.FontHinting, val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "font.thickness")) {
            const v = std.fmt.parseFloat(f32, val) catch return error.InvalidValue;
            if (std.math.isNan(v) or v < -1.0 or v > 2.0) return error.InvalidValue;
            e.draft.thickness = v;
        } else if (std.mem.eql(u8, key, "font.contrast")) {
            const v = std.fmt.parseFloat(f32, val) catch return error.InvalidValue;
            if (std.math.isNan(v) or v < 0.1 or v > 4.0) return error.InvalidValue;
            e.draft.contrast = v;
        } else if (std.mem.eql(u8, key, "font.ligatures")) {
            e.draft.ligatures = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "font.offset.x")) {
            const v = std.fmt.parseInt(i32, val, 10) catch return error.InvalidValue;
            if (v < -64 or v > 64) return error.InvalidValue;
            e.draft.offset_x = v;
        } else if (std.mem.eql(u8, key, "font.offset.y")) {
            const v = std.fmt.parseInt(i32, val, 10) catch return error.InvalidValue;
            if (v < -64 or v > 64) return error.InvalidValue;
            e.draft.offset_y = v;
        } else if (std.mem.eql(u8, key, "cursor.style.shape")) {
            if (std.mem.eql(u8, val, "Block")) e.draft.cursor_shape = .block else if (std.mem.eql(u8, val, "Beam")) e.draft.cursor_shape = .beam else if (std.mem.eql(u8, val, "Underline")) e.draft.cursor_shape = .underline else return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "cursor.style.blinking")) {
            if (std.mem.eql(u8, val, "On") or std.mem.eql(u8, val, "Always") or std.mem.eql(u8, val, "true")) e.draft.cursor_blink = true else if (std.mem.eql(u8, val, "Off") or std.mem.eql(u8, val, "Never") or std.mem.eql(u8, val, "false")) e.draft.cursor_blink = false else return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "cursor.blink_interval")) {
            const v = std.fmt.parseInt(u32, val, 10) catch return error.InvalidValue;
            if (v < 10 or v > 60_000) return error.InvalidValue;
            e.draft.blink_interval = v;
        } else if (std.mem.eql(u8, key, "cursor.unfocused_hollow")) {
            e.draft.unfocused_hollow = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "scrolling.history")) {
            const v = std.fmt.parseInt(usize, val, 10) catch return error.InvalidValue;
            if (v > 1_000_000) return error.InvalidValue;
            e.draft.history = v;
        } else if (std.mem.eql(u8, key, "scrolling.multiplier")) {
            const v = std.fmt.parseInt(i32, val, 10) catch return error.InvalidValue;
            if (v < 0 or v > 1000) return error.InvalidValue;
            e.draft.scroll_multiplier = v;
        } else if (std.mem.eql(u8, key, "selection.save_to_clipboard")) {
            e.draft.copy_on_select = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "general.live_config_reload")) {
            e.draft.live_reload = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "general.save_session")) {
            e.draft.save_session = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.mux.show_tab_bar")) {
            e.draft.show_tab_bar = std.meta.stringToEnum(config.modules.TabBarVisibility, val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.mux.split_gap")) {
            const v = std.fmt.parseInt(i32, val, 10) catch return error.InvalidValue;
            if (v < 0 or v > 24) return error.InvalidValue;
            e.draft.split_gap = v;
        } else if (std.mem.eql(u8, key, "modules.links.enabled")) {
            e.draft.mod_links = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.hints.enabled")) {
            e.draft.mod_hints = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.search.enabled")) {
            e.draft.mod_search = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.vi_mode.enabled")) {
            e.draft.mod_vi_mode = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.command_palette.enabled")) {
            e.draft.mod_command_palette = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.mux.enabled")) {
            e.draft.mod_mux = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.shell_integration.enabled")) {
            e.draft.mod_shell_integration = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.notifications.enabled")) {
            e.draft.mod_notifications = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.paste_guard.enabled")) {
            e.draft.mod_paste_guard = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.graphics.enabled")) {
            e.draft.mod_graphics = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.boxdraw.enabled")) {
            e.draft.mod_boxdraw = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.color_emoji.enabled")) {
            e.draft.mod_color_emoji = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.primary_selection.enabled")) {
            e.draft.mod_primary_selection = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.fractional_scale.enabled")) {
            e.draft.mod_fractional_scale = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.ime.enabled")) {
            e.draft.mod_ime = parseBoolStr(val) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "modules.kitty_keyboard.enabled")) {
            e.draft.mod_kitty_keyboard = parseBoolStr(val) orelse return error.InvalidValue;
        } else {
            return error.UnknownKey;
        }
        e.clearStatus();
        e.gen +%= 1;
    }

    /// Generates a comment-preserving TOML document patched with all changes between `original` and `draft`.
    pub fn renderPatchedToml(e: *const Editor, gpa: Allocator, original_toml: []const u8) Allocator.Error![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var patches: std.ArrayList(config.editor_toml.Patch) = .empty;
        const d = &e.draft;
        const o = &e.original;

        if (d.fieldModified(o, .theme)) {
            const tn = d.theme_name.items;
            if (std.mem.eql(u8, tn, "dark") or std.mem.eql(u8, tn, "light")) {
                const q = try config.editor_toml.formatStringAlloc(arena, tn);
                try patches.append(arena, .{ .section = "colors", .key = "theme", .value = q });
                try patches.append(arena, .{ .section = "modules.theme", .key = "mode", .value = q });
            } else {
                const sq = try config.editor_toml.formatStringAlloc(arena, tn);
                const is_dark = if (config.themes.builtinByName(tn)) |entry| entry.is_dark else true;
                const mode_q = if (is_dark) "\"dark\"" else "\"light\"";
                try patches.append(arena, .{ .section = "colors", .key = "scheme", .value = sq });
                try patches.append(arena, .{ .section = "colors", .key = "theme", .value = mode_q });
                try patches.append(arena, .{ .section = "modules.theme", .key = "mode", .value = mode_q });
            }
        }
        if (d.fieldModified(o, .opacity)) {
            const vs = try std.fmt.allocPrint(arena, "{d:.2}", .{d.opacity});
            try patches.append(arena, .{ .section = "window", .key = "opacity", .value = vs });
            try patches.append(arena, .{ .section = "modules.appearance", .key = "opacity", .value = vs });
        }
        if (d.fieldModified(o, .opacity_cells)) {
            const vs = if (d.opacity_cells) "true" else "false";
            try patches.append(arena, .{ .section = "window", .key = "opacity_cells", .value = vs });
            try patches.append(arena, .{ .section = "modules.appearance", .key = "opacity_cells", .value = vs });
        }
        if (d.fieldModified(o, .blur)) {
            const vs = if (d.blur) "true" else "false";
            try patches.append(arena, .{ .section = "window", .key = "blur", .value = vs });
            try patches.append(arena, .{ .section = "modules.appearance", .key = "blur", .value = vs });
        }
        if (d.fieldModified(o, .pad_x) or d.fieldModified(o, .pad_y)) {
            const inline_v = try std.fmt.allocPrint(arena, "{{ x = {d}, y = {d} }}", .{ d.pad_x, d.pad_y });
            const xs = try std.fmt.allocPrint(arena, "{d}", .{d.pad_x});
            const ys = try std.fmt.allocPrint(arena, "{d}", .{d.pad_y});
            try patches.append(arena, .{ .section = "window", .key = "padding", .value = inline_v, .sub_section = "window.padding", .sub_key = "x", .sub_value = xs });
            try patches.append(arena, .{ .section = "window", .key = "padding", .value = inline_v, .sub_section = "window.padding", .sub_key = "y", .sub_value = ys });
        }
        if (d.fieldModified(o, .dynamic_padding)) {
            try patches.append(arena, .{ .section = "window", .key = "dynamic_padding", .value = if (d.dynamic_padding) "true" else "false" });
        }
        if (d.fieldModified(o, .gamma_blending)) {
            const vs = if (d.gamma_blending) "true" else "false";
            try patches.append(arena, .{ .section = "window", .key = "gamma_blending", .value = vs });
            try patches.append(arena, .{ .section = "modules.renderer", .key = "gamma_blending", .value = vs });
        }
        if (d.fieldModified(o, .font_family)) {
            const fq = try config.editor_toml.formatStringAlloc(arena, d.font_family.items);
            const iv = try std.fmt.allocPrint(arena, "{{ family = {s} }}", .{fq});
            try patches.append(arena, .{ .section = "font", .key = "normal", .value = iv, .sub_section = "font.normal", .sub_key = "family", .sub_value = fq });
        }
        if (d.fieldModified(o, .font_size)) {
            const vs = try std.fmt.allocPrint(arena, "{d:.2}", .{d.font_size});
            try patches.append(arena, .{ .section = "font", .key = "size", .value = vs });
        }
        if (d.fieldModified(o, .antialias)) {
            const vs = try std.fmt.allocPrint(arena, "\"{s}\"", .{@tagName(d.antialias)});
            try patches.append(arena, .{ .section = "font", .key = "antialias", .value = vs });
        }
        if (d.fieldModified(o, .hinting)) {
            const vs = try std.fmt.allocPrint(arena, "\"{s}\"", .{@tagName(d.hinting)});
            try patches.append(arena, .{ .section = "font", .key = "hinting", .value = vs });
        }
        if (d.fieldModified(o, .thickness)) {
            const vs = try std.fmt.allocPrint(arena, "{d:.2}", .{d.thickness});
            try patches.append(arena, .{ .section = "font", .key = "thickness", .value = vs });
        }
        if (d.fieldModified(o, .contrast)) {
            const vs = try std.fmt.allocPrint(arena, "{d:.2}", .{d.contrast});
            try patches.append(arena, .{ .section = "font", .key = "contrast", .value = vs });
        }
        if (d.fieldModified(o, .ligatures)) {
            const vs = if (d.ligatures) "true" else "false";
            try patches.append(arena, .{ .section = "font", .key = "ligatures", .value = vs });
            try patches.append(arena, .{ .section = "modules.ligatures", .key = "enabled", .value = vs });
        }
        if (d.fieldModified(o, .offset_x) or d.fieldModified(o, .offset_y)) {
            const inline_v = try std.fmt.allocPrint(arena, "{{ x = {d}, y = {d} }}", .{ d.offset_x, d.offset_y });
            const xs = try std.fmt.allocPrint(arena, "{d}", .{d.offset_x});
            const ys = try std.fmt.allocPrint(arena, "{d}", .{d.offset_y});
            try patches.append(arena, .{ .section = "font", .key = "offset", .value = inline_v, .sub_section = "font.offset", .sub_key = "x", .sub_value = xs });
            try patches.append(arena, .{ .section = "font", .key = "offset", .value = inline_v, .sub_section = "font.offset", .sub_key = "y", .sub_value = ys });
        }
        if (d.fieldModified(o, .cursor_shape) or d.fieldModified(o, .cursor_blink)) {
            const shape_s: []const u8 = switch (d.cursor_shape) {
                .block => "Block",
                .beam => "Beam",
                .underline => "Underline",
            };
            const blink_s: []const u8 = if (d.cursor_blink) "On" else "Off";
            const inline_v = try std.fmt.allocPrint(arena, "{{ shape = \"{s}\", blinking = \"{s}\" }}", .{ shape_s, blink_s });
            const sq = try std.fmt.allocPrint(arena, "\"{s}\"", .{shape_s});
            const bq = try std.fmt.allocPrint(arena, "\"{s}\"", .{blink_s});
            try patches.append(arena, .{ .section = "cursor", .key = "style", .value = inline_v, .sub_section = "cursor.style", .sub_key = "shape", .sub_value = sq });
            try patches.append(arena, .{ .section = "cursor", .key = "style", .value = inline_v, .sub_section = "cursor.style", .sub_key = "blinking", .sub_value = bq });
        }
        if (d.fieldModified(o, .blink_interval)) {
            const vs = try std.fmt.allocPrint(arena, "{d}", .{d.blink_interval});
            try patches.append(arena, .{ .section = "cursor", .key = "blink_interval", .value = vs });
        }
        if (d.fieldModified(o, .unfocused_hollow)) {
            try patches.append(arena, .{ .section = "cursor", .key = "unfocused_hollow", .value = if (d.unfocused_hollow) "true" else "false" });
        }
        if (d.fieldModified(o, .history)) {
            const vs = try std.fmt.allocPrint(arena, "{d}", .{d.history});
            try patches.append(arena, .{ .section = "scrolling", .key = "history", .value = vs });
        }
        if (d.fieldModified(o, .scroll_multiplier)) {
            const vs = try std.fmt.allocPrint(arena, "{d}", .{d.scroll_multiplier});
            try patches.append(arena, .{ .section = "scrolling", .key = "multiplier", .value = vs });
        }
        if (d.fieldModified(o, .copy_on_select)) {
            try patches.append(arena, .{ .section = "selection", .key = "save_to_clipboard", .value = if (d.copy_on_select) "true" else "false" });
        }
        if (d.fieldModified(o, .show_tab_bar)) {
            const vs = try std.fmt.allocPrint(arena, "\"{s}\"", .{@tagName(d.show_tab_bar)});
            try patches.append(arena, .{ .section = "modules.mux", .key = "show_tab_bar", .value = vs });
        }
        if (d.fieldModified(o, .split_gap)) {
            const vs = try std.fmt.allocPrint(arena, "{d}", .{d.split_gap});
            try patches.append(arena, .{ .section = "modules.mux", .key = "split_gap", .value = vs });
        }
        if (d.fieldModified(o, .title)) {
            const tq = try config.editor_toml.formatStringAlloc(arena, d.title.items);
            try patches.append(arena, .{ .section = "window", .key = "title", .value = tq });
        }
        if (d.fieldModified(o, .dynamic_title)) {
            try patches.append(arena, .{ .section = "window", .key = "dynamic_title", .value = if (d.dynamic_title) "true" else "false" });
        }
        if (d.fieldModified(o, .live_reload)) {
            try patches.append(arena, .{ .section = "general", .key = "live_config_reload", .value = if (d.live_reload) "true" else "false" });
        }
        if (d.fieldModified(o, .save_session)) {
            try patches.append(arena, .{ .section = "general", .key = "save_session", .value = if (d.save_session) "true" else "false" });
        }

        const mod_map = [_]struct { f: Field, sec: []const u8 }{
            .{ .f = .mod_links, .sec = "modules.links" },
            .{ .f = .mod_hints, .sec = "modules.hints" },
            .{ .f = .mod_search, .sec = "modules.search" },
            .{ .f = .mod_vi_mode, .sec = "modules.vi_mode" },
            .{ .f = .mod_command_palette, .sec = "modules.command_palette" },
            .{ .f = .mod_mux, .sec = "modules.mux" },
            .{ .f = .mod_shell_integration, .sec = "modules.shell_integration" },
            .{ .f = .mod_notifications, .sec = "modules.notifications" },
            .{ .f = .mod_paste_guard, .sec = "modules.paste_guard" },
            .{ .f = .mod_graphics, .sec = "modules.graphics" },
            .{ .f = .mod_boxdraw, .sec = "modules.boxdraw" },
            .{ .f = .mod_color_emoji, .sec = "modules.color_emoji" },
            .{ .f = .mod_primary_selection, .sec = "modules.primary_selection" },
            .{ .f = .mod_fractional_scale, .sec = "modules.fractional_scale" },
            .{ .f = .mod_ime, .sec = "modules.ime" },
            .{ .f = .mod_kitty_keyboard, .sec = "modules.kitty_keyboard" },
        };
        for (mod_map) |mm| {
            if (d.fieldModified(o, mm.f)) {
                const on = boolPtr(@constCast(d), mm.f).?.*;
                try patches.append(arena, .{ .section = mm.sec, .key = "enabled", .value = if (on) "true" else "false" });
            }
        }

        return config.editor_toml.applyPatches(gpa, original_toml, patches.items);
    }

    pub fn handleKey(
        e: *Editor,
        gpa: Allocator,
        key: input.Key,
        text_cp: ?u21,
        mods: input.Mods,
        kind: input.KeyEventKind,
    ) Result {
        if (kind == .release) return .{};
        var res: Result = .{ .redraw = true };
        const fields = fieldsForCategory(e.category);

        if (e.editing_text) {
            const f = e.selectedField() orelse {
                e.editing_text = false;
                return res;
            };
            switch (key) {
                .escape => {
                    e.editing_text = false;
                    e.edit_buf.clearRetainingCapacity();
                    e.clearStatus();
                },
                .enter => {
                    if (e.commitInlineEdit(gpa, f)) res.preview = true;
                },
                .backspace => {
                    if (e.edit_buf.items.len > 0) {
                        var i = e.edit_buf.items.len - 1;
                        while (i > 0 and (e.edit_buf.items[i] & 0xc0) == 0x80) i -= 1;
                        e.edit_buf.items.len = i;
                    }
                },
                else => if (!mods.ctrl and !mods.alt and !mods.super) {
                    if (text_cp) |cp| if (cp >= 0x20 and cp != 0x7f) {
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &buf) catch return res;
                        if (e.edit_buf.items.len + n <= 60) {
                            e.edit_buf.appendSlice(gpa, buf[0..n]) catch {};
                        }
                    };
                },
            }
            e.gen +%= 1;
            return res;
        }

        if (mods.ctrl) {
            switch (key) {
                .char('S') => {
                    res.save = true;
                    return res;
                },
                .char('V') => {
                    res.validate = true;
                    return res;
                },
                .char('Z') => {
                    e.revertAll(gpa);
                    res.preview = true;
                    return res;
                },
                else => {},
            }
        }

        switch (key) {
            .escape => {
                e.revertAll(gpa);
                e.close();
                res.revert = true;
            },
            .tab => {
                const delta: i32 = if (mods.shift) -1 else 1;
                const next: usize = @intCast(@mod(@as(i32, @intCast(@intFromEnum(e.category))) + delta, 5));
                e.switchCategory(@enumFromInt(next));
            },
            .char('1') => e.switchCategory(.appearance),
            .char('2') => e.switchCategory(.font),
            .char('3') => e.switchCategory(.cursor_scroll),
            .char('4') => e.switchCategory(.mux_ui),
            .char('5') => e.switchCategory(.modules),
            .up, .char('K') => {
                if (fields.len > 0) {
                    e.selected = if (e.selected == 0) fields.len - 1 else e.selected - 1;
                    e.ensureVisible(10);
                }
            },
            .down, .char('J') => {
                if (fields.len > 0) {
                    e.selected = (e.selected + 1) % fields.len;
                    e.ensureVisible(10);
                }
            },
            .left, .char('H'), .char('-') => {
                if (e.selectedField()) |f| {
                    if (e.adjustField(gpa, f, -1, mods.shift)) res.preview = true;
                }
            },
            .right, .char('L'), .char('='), .keypad_add => {
                if (e.selectedField()) |f| {
                    if (e.adjustField(gpa, f, 1, mods.shift)) res.preview = true;
                }
            },
            .char(' '), .enter => {
                if (e.selectedField()) |f| {
                    switch (fieldKind(f)) {
                        .toggle, .choice => if (e.adjustField(gpa, f, 1, mods.shift)) {
                            res.preview = true;
                        },
                        .number, .text => e.beginInlineEdit(gpa, f),
                    }
                }
            },
            .backspace => {
                if (e.revertSelected(gpa)) res.preview = true;
            },
            else => {},
        }
        e.gen +%= 1;
        return res;
    }

    pub fn handleMouse(
        e: *Editor,
        gpa: Allocator,
        px: i32,
        py: i32,
        area_x: i32,
        area_y: i32,
        area_w: i32,
        area_h: i32,
        cell_w: u32,
        cell_h: u32,
    ) Result {
        const lay = render.configEditorLayout(area_x, area_y, area_w, area_h, cell_w, cell_h);
        var res: Result = .{ .redraw = true };

        if (!lay.box.contains(px, py)) return .{};

        // Category tabs
        for (lay.tabs, 0..) |tr, ti| {
            if (tr.contains(px, py)) {
                e.switchCategory(@enumFromInt(ti));
                return res;
            }
        }

        // Bottom buttons: Save, Check, Revert, Cancel
        for (lay.btns, 0..) |br, bi| {
            if (br.contains(px, py)) {
                switch (bi) {
                    0 => res.save = true,
                    1 => res.validate = true,
                    2 => {
                        e.revertAll(gpa);
                        res.preview = true;
                    },
                    3 => {
                        e.revertAll(gpa);
                        e.close();
                        res.revert = true;
                    },
                    else => {},
                }
                return res;
            }
        }

        // Setting rows
        const fields = fieldsForCategory(e.category);
        if (py >= lay.list_y and py < lay.list_y + @as(i32, @intCast(lay.vis_rows)) * lay.row_h) {
            const rel: usize = @intCast(@divTrunc(py - lay.list_y, lay.row_h));
            const idx = e.scroll_top + rel;
            if (idx < fields.len) {
                e.editing_text = false;
                e.selected = idx;
                const f = fields[idx];
                if (px >= lay.val_x0 and px < lay.val_x1) {
                    switch (fieldKind(f)) {
                        .toggle, .choice => if (e.adjustField(gpa, f, 1, false)) {
                            res.preview = true;
                        },
                        .number => {
                            const mid = lay.val_x0 + @divTrunc(lay.val_x1 - lay.val_x0, 2);
                            const dir: i32 = if (px < mid) -1 else 1;
                            if (e.adjustField(gpa, f, dir, false)) res.preview = true;
                        },
                        .text => e.beginInlineEdit(gpa, f),
                    }
                }
                e.gen +%= 1;
            }
        }
        return res;
    }

    pub fn handleWheel(e: *Editor, delta_lines: i32, vis_rows: usize) Result {
        const fields = fieldsForCategory(e.category);
        if (fields.len == 0 or delta_lines == 0) return .{};
        const dir: i32 = if (delta_lines > 0) -1 else 1;
        const next = std.math.clamp(@as(i32, @intCast(e.selected)) + dir, 0, @as(i32, @intCast(fields.len - 1)));
        e.selected = @intCast(next);
        e.ensureVisible(vis_rows);
        e.gen +%= 1;
        return .{ .redraw = true };
    }

    pub fn buildView(e: *Editor, vis_rows: usize) render.ConfigEditorView {
        const fields = fieldsForCategory(e.category);
        const vr = @min(e.row_buf.len, @max(1, vis_rows));
        e.ensureVisible(vr);
        const end = @min(fields.len, e.scroll_top + vr);
        var count: usize = 0;
        for (e.scroll_top..end) |fi| {
            const f = fields[fi];
            const is_sel = fi == e.selected;
            const is_edit = is_sel and e.editing_text;
            const val_s = if (is_edit)
                e.edit_buf.items
            else
                e.formatFieldValue(f, &e.val_bufs[count]);
            e.row_buf[count] = .{
                .label = fieldLabel(f),
                .value = val_s,
                .kind = fieldKind(f),
                .selected = is_sel,
                .modified = e.draft.fieldModified(&e.original, f),
                .editing = is_edit,
            };
            count += 1;
        }
        return .{
            .tabs = category_labels,
            .active_tab = @intFromEnum(e.category),
            .rows = e.row_buf[0..count],
            .scroll_top = e.scroll_top,
            .total_rows = fields.len,
            .modified_count = e.dirtyCount(),
            .status_text = e.statusText(),
            .status_ok = e.status_ok,
            .status_error = e.status_error,
            .editing_text = e.editing_text,
        };
    }
};

test "config editor: navigation, inline validation, revert, cancel, patching, and mouse" {
    const gpa = std.testing.allocator;
    var ed: Editor = .{};
    defer ed.deinit(gpa);

    const cfg: config.Config = .{};
    ed.open(gpa, &cfg, "dark", &.{ "zterm-dark", "foot", "tokyo-night" });
    try std.testing.expect(ed.active);
    try std.testing.expectEqual(@as(usize, 0), ed.dirtyCount());

    // Change theme (Appearance row 0)
    var r = ed.handleKey(gpa, .right, null, .{}, .press);
    try std.testing.expect(r.preview);
    try std.testing.expectEqualStrings("light", ed.draft.theme_name.items);
    try std.testing.expectEqual(@as(usize, 1), ed.dirtyCount());

    // Step down to opacity and decrease
    _ = ed.handleKey(gpa, .down, null, .{}, .press);
    r = ed.handleKey(gpa, .left, null, .{}, .press);
    try std.testing.expect(r.preview);
    try std.testing.expectApproxEqAbs(@as(f32, 0.95), ed.draft.opacity, 0.001);
    try std.testing.expectEqual(@as(usize, 2), ed.dirtyCount());

    // Revert single selected field (opacity)
    r = ed.handleKey(gpa, .backspace, null, .{}, .press);
    try std.testing.expect(r.preview);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), ed.draft.opacity, 0.001);
    try std.testing.expectEqual(@as(usize, 1), ed.dirtyCount());

    // Inline edit invalid opacity rejected
    _ = ed.handleKey(gpa, .enter, null, .{}, .press);
    try std.testing.expect(ed.editing_text);
    ed.edit_buf.clearRetainingCapacity();
    try ed.edit_buf.appendSlice(gpa, "9.9");
    r = ed.handleKey(gpa, .enter, null, .{}, .press);
    try std.testing.expect(!r.preview);
    try std.testing.expect(ed.status_error);
    // Valid opacity accepted
    ed.edit_buf.clearRetainingCapacity();
    try ed.edit_buf.appendSlice(gpa, "0.85");
    r = ed.handleKey(gpa, .enter, null, .{}, .press);
    try std.testing.expect(r.preview);
    try std.testing.expect(!ed.editing_text);
    try std.testing.expectApproxEqAbs(@as(f32, 0.85), ed.draft.opacity, 0.001);

    // setFieldByKey + renderPatchedToml passes strict validation and parses back
    try ed.setFieldByKey(gpa, "colors.scheme", "tokyo-night");
    try ed.setFieldByKey(gpa, "font.hinting", "slight");
    try ed.setFieldByKey(gpa, "font.thickness", "0.4");
    try ed.setFieldByKey(gpa, "font.contrast", "1.5");
    try ed.setFieldByKey(gpa, "modules.links.enabled", "false");
    try std.testing.expectError(error.InvalidValue, ed.setFieldByKey(gpa, "window.opacity", "5.0"));
    try std.testing.expectError(error.UnknownKey, ed.setFieldByKey(gpa, "no.such.key", "1"));

    const patched = try ed.renderPatchedToml(gpa, config.template_toml);
    defer gpa.free(patched);
    var rep = try config.validate.checkTomlString(gpa, "patched.toml", patched);
    defer rep.deinit(gpa);
    try std.testing.expect(rep.ok());

    // Mouse: click Font tab, click Save button, click Cancel button
    const lay = render.configEditorLayout(0, 0, 800, 600, 9, 18);
    _ = ed.handleMouse(gpa, lay.tabs[1].x + 2, lay.tabs[1].y + 2, 0, 0, 800, 600, 9, 18);
    try std.testing.expectEqual(Category.font, ed.category);

    r = ed.handleMouse(gpa, lay.btns[0].x + 2, lay.btns[0].y + 2, 0, 0, 800, 600, 9, 18);
    try std.testing.expect(r.save);

    r = ed.handleMouse(gpa, lay.btns[3].x + 2, lay.btns[3].y + 2, 0, 0, 800, 600, 9, 18);
    try std.testing.expect(r.revert);
    try std.testing.expect(!ed.active);
    try std.testing.expectEqual(@as(usize, 0), ed.dirtyCount());
}
