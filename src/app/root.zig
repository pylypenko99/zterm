//! Platform-independent application state: scrollback, selection, Vi mode,
//! history search, prompt navigation, bindings, mouse and clipboard helpers.
const std = @import("std");
const core = @import("core");
const input = @import("input");
const config = @import("config");
const render = @import("render");
pub const config_editor = @import("config_editor.zig");
pub const mux = @import("mux.zig");
pub const palette_ui = @import("palette_ui.zig");
pub const session = @import("session.zig");

const Terminal = core.terminal.Terminal;
const Parser = core.parser.Parser;
const Selection = core.selection.Selection;
const Point = core.selection.Point;
const Search = core.search.Search;
const SearchDir = core.search.Direction;
const Config = config.Config;

/// Side effects requested by an input handler. The front end executes them outside the terminal lock.
pub const Effects = struct {
    write_buf: [64]u8 = undefined,
    write_len: usize = 0,
    redraw: bool = false,
    copy: bool = false,
    primary_copy: bool = false,
    paste: bool = false,
    primary_paste: bool = false,
    confirm_paste_raw: bool = false,
    confirm_paste_flat: bool = false,
    copy_last_output: bool = false,
    pipe_last_output: bool = false,
    pipe_scrollback: bool = false,
    toggle_theme: bool = false,
    choose_theme_open: bool = false,
    theme_preview_buf: [64]u8 = undefined,
    theme_preview_len: usize = 0,
    theme_apply_buf: [64]u8 = undefined,
    theme_apply_len: usize = 0,
    theme_revert: bool = false,
    profile_picker_open: bool = false,
    profile_picker_window: bool = false,
    profile_launch_buf: [64]u8 = undefined,
    profile_launch_len: usize = 0,
    profile_launch_window: bool = false,
    config_editor_open: bool = false,
    config_editor_preview: bool = false,
    config_editor_validate: bool = false,
    config_editor_save: bool = false,
    config_editor_revert: bool = false,
    reload_config: bool = false,
    new_tab: bool = false,
    close_pane: bool = false,
    next_tab: bool = false,
    prev_tab: bool = false,
    split_horizontal: bool = false,
    split_vertical: bool = false,
    focus_pane: ?mux.FocusDir = null,
    resize_pane: ?mux.FocusDir = null,
    rename_tab_open: bool = false,
    rename_tab_commit: bool = false,
    rename_tab_buf: [128]u8 = undefined,
    rename_tab_len: usize = 0,
    toggle_pin_tab: bool = false,
    move_tab_delta: i8 = 0,
    toggle_pane_zoom: bool = false,
    toggle_broadcast_input: bool = false,
    opacity_delta: f32 = 0,
    opacity_reset: bool = false,
    font_size: ?f32 = null,
    fullscreen: bool = false,
    maximize: bool = false,
    minimize: bool = false,
    new_window: bool = false,
    save_session: bool = false,
    restore_session: bool = false,
    detach_session: bool = false,
    quit: bool = false,
    url_buf: [2048]u8 = undefined,
    url_len: usize = 0,
    copy_buf: [2048]u8 = undefined,
    copy_len: usize = 0,
    path_buf: [512]u8 = undefined,
    path_len: usize = 0,
    hint_cmd: ?[]const []const u8 = null,
    hint_arg_buf: [2048]u8 = undefined,
    hint_arg_len: usize = 0,
    command: ?[]const []const u8 = null,
    chars: ?[]const u8 = null,
    /// True if the input should be forwarded to the OS text-input path (e.g. IME / char event).
    unhandled: bool = false,

    pub fn openUrl(e: *const Effects) ?[]const u8 {
        return if (e.url_len > 0) e.url_buf[0..e.url_len] else null;
    }

    pub fn setOpenUrl(e: *Effects, uri: []const u8) void {
        if (uri.len == 0 or uri.len > e.url_buf.len) return;
        @memcpy(e.url_buf[0..uri.len], uri);
        e.url_len = uri.len;
    }

    pub fn copyText(e: *const Effects) ?[]const u8 {
        return if (e.copy_len > 0) e.copy_buf[0..e.copy_len] else null;
    }

    pub fn setCopyText(e: *Effects, txt: []const u8) void {
        if (txt.len == 0 or txt.len > e.copy_buf.len) return;
        @memcpy(e.copy_buf[0..txt.len], txt);
        e.copy_len = txt.len;
    }

    pub fn openPath(e: *const Effects) ?[]const u8 {
        return if (e.path_len > 0) e.path_buf[0..e.path_len] else null;
    }

    pub fn setOpenPath(e: *Effects, p: []const u8) void {
        if (p.len == 0 or p.len > e.path_buf.len) return;
        @memcpy(e.path_buf[0..p.len], p);
        e.path_len = p.len;
    }

    pub fn hintArg(e: *const Effects) []const u8 {
        return e.hint_arg_buf[0..e.hint_arg_len];
    }

    pub fn setHintCommand(e: *Effects, cmd: []const []const u8, arg: []const u8) void {
        if (cmd.len == 0 or arg.len > e.hint_arg_buf.len) return;
        e.hint_cmd = cmd;
        @memcpy(e.hint_arg_buf[0..arg.len], arg);
        e.hint_arg_len = arg.len;
    }

    pub fn renameTabText(e: *const Effects) []const u8 {
        return e.rename_tab_buf[0..e.rename_tab_len];
    }

    pub fn setRenameTab(e: *Effects, txt: []const u8) void {
        const n = @min(txt.len, e.rename_tab_buf.len);
        @memcpy(e.rename_tab_buf[0..n], txt[0..n]);
        e.rename_tab_len = n;
    }

    pub fn themePreview(e: *const Effects) ?[]const u8 {
        return if (e.theme_preview_len > 0) e.theme_preview_buf[0..e.theme_preview_len] else null;
    }

    pub fn setThemePreview(e: *Effects, name: []const u8) void {
        if (name.len == 0 or name.len > e.theme_preview_buf.len) return;
        @memcpy(e.theme_preview_buf[0..name.len], name);
        e.theme_preview_len = name.len;
    }

    pub fn themeApply(e: *const Effects) ?[]const u8 {
        return if (e.theme_apply_len > 0) e.theme_apply_buf[0..e.theme_apply_len] else null;
    }

    pub fn setThemeApply(e: *Effects, name: []const u8) void {
        if (name.len == 0 or name.len > e.theme_apply_buf.len) return;
        @memcpy(e.theme_apply_buf[0..name.len], name);
        e.theme_apply_len = name.len;
    }

    pub fn profileLaunch(e: *const Effects) ?[]const u8 {
        return if (e.profile_launch_len > 0) e.profile_launch_buf[0..e.profile_launch_len] else null;
    }

    pub fn setProfileLaunch(e: *Effects, name: []const u8, as_window: bool) void {
        if (name.len == 0 or name.len > e.profile_launch_buf.len) return;
        @memcpy(e.profile_launch_buf[0..name.len], name);
        e.profile_launch_len = name.len;
        e.profile_launch_window = as_window;
    }

    pub fn writeSlice(e: *Effects) []const u8 {
        return e.write_buf[0..e.write_len];
    }

    pub fn appendWrite(e: *Effects, bytes: []const u8) void {
        if (bytes.len > e.write_buf.len - e.write_len) return;
        @memcpy(e.write_buf[e.write_len..][0..bytes.len], bytes);
        e.write_len += bytes.len;
    }
};

pub const HintsMode = enum(u8) { off, urls, quick_select };

pub const MouseEventKind = enum { press, release, motion };

/// Distributes leftover pixels evenly around the terminal grid when `dynamic_padding` is enabled.
pub fn contentPadding(
    rect_w: i32,
    rect_h: i32,
    cols: usize,
    lines: usize,
    cell_w: u32,
    cell_h: u32,
    base_pad_x: i32,
    base_pad_y: i32,
    dynamic_padding: bool,
) [2]i32 {
    const bx = @max(0, base_pad_x);
    const by = @max(0, base_pad_y);
    if (!dynamic_padding) return .{ bx, by };
    const used_w: i32 = @intCast(cols * cell_w);
    const used_h: i32 = @intCast(lines * cell_h);
    return .{
        @max(bx, @divTrunc(rect_w - used_w, 2)),
        @max(by, @divTrunc(rect_h - used_h, 2)),
    };
}

/// Maps a physical pixel `(px, py)` inside pane rect `(rect_x, rect_y)` with effective padding
/// `(pad_x, pad_y)` to a clamped `(col, line)` cell coordinate.
pub fn cellAtPixel(
    px: i32,
    py: i32,
    rect_x: i32,
    rect_y: i32,
    pad_x: i32,
    pad_y: i32,
    cell_w: u32,
    cell_h: u32,
    cols: usize,
    lines: usize,
) [2]usize {
    const col = @divFloor(px - rect_x - pad_x, @as(i32, @intCast(cell_w)));
    const line = @divFloor(py - rect_y - pad_y, @as(i32, @intCast(cell_h)));
    return .{
        @intCast(std.math.clamp(col, 0, @as(i32, @intCast(cols - 1)))),
        @intCast(std.math.clamp(line, 0, @as(i32, @intCast(lines - 1)))),
    };
}

/// Converts a Wayland 24.8 fixed-point logical coordinate at fractional scale `scale_120`
/// (120 = 100%, 150 = 125%) to a physical pixel index without integer-truncation bias.
pub fn fixedToPhys(fixed_24_8: i32, scale_120: u32) i32 {
    return @intCast(@divFloor(@as(i64, fixed_24_8) * @as(i64, scale_120), 120 * 256));
}

pub const State = struct {
    gpa: std.mem.Allocator,
    cfg: Config,
    font_size: f32,
    term: Terminal,
    parser: Parser,
    offset: usize = 0,
    selection: ?Selection = null,
    selecting: bool = false,
    clicks: u32 = 0,
    click_time_ms: u64 = 0,
    click_px: [2]i32 = .{ 0, 0 },
    click_cell: [2]usize = .{ 0, 0 },
    held: ?u8 = null,
    reported: [2]usize = .{ 0, 0 },
    focused: bool = true,
    cursor_on: bool = true,
    sync_since_ms: u64 = 0,
    vi_mode: bool = false,
    vi_pos: Point = .{ .row = 0, .x = 0 },
    vi_select: bool = false,
    search: Search = .{},
    hovered_url: ?core.url.Span = null,
    hovered_uri: std.ArrayList(u8) = .empty,
    press_focused: bool = false,
    press_had_selection: bool = false,
    press_url_span: ?core.url.Span = null,
    hints_active: bool = false,
    hints_mode: HintsMode = .off,
    hints_gen: u64 = 0,
    visible_hits: std.ArrayList(core.hints.Hit) = .empty,
    render_hints: std.ArrayList(core.url.Hint) = .empty,
    palette: palette_ui.Palette = .{},
    picker: palette_ui.Picker = .{},
    editor: config_editor.Editor = .{},
    editor_view_buf: render.ConfigEditorView = undefined,
    rename_tab_active: bool = false,
    rename_tab_input: std.ArrayList(u8) = .empty,
    pending_paste_active: bool = false,
    pending_paste: std.ArrayList(u8) = .empty,
    pending_paste_lines: usize = 0,
    overlay_gen: u64 = 0,
    overlay_buf: render.Overlay = .{ .title = "" },
    overlay_items_buf: [10]render.OverlayItem = undefined,
    overlay_prompt_buf: [256]u8 = undefined,
    overlay_title_buf: [128]u8 = undefined,
    cmd_start_ms: u64 = 0,
    notify_buf: [128]u8 = undefined,
    dark_palette: core.palette.Palette = .{},
    light_palette: core.palette.Palette = core.palette.lightDefault(),
    status_buf: [256]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, cfg: Config) !State {
        var term = try Terminal.init(gpa, cfg.cols, cfg.lines, cfg.history);
        const light = cfg.colors_light orelse core.palette.lightDefault();
        const is_dark = cfg.modules.theme.mode != .light;
        term.is_dark = is_dark;
        term.base_colors = if (is_dark) cfg.colors else light;
        term.colors = term.base_colors;
        term.palette_gen +%= 1;
        var s: State = .{
            .gpa = gpa,
            .cfg = cfg,
            .font_size = cfg.font_size,
            .term = term,
            .parser = .{ .gpa = gpa },
            .dark_palette = cfg.colors,
            .light_palette = light,
        };
        s.syncModules();
        return s;
    }

    /// Applies `s.cfg.modules` to terminal feature flags and clears state of newly disabled modules.
    pub fn syncModules(s: *State) void {
        const m = s.cfg.modules;
        s.term.features = .{
            .osc8 = m.links.enabled and m.links.osc8,
            .osc9 = m.notifications.enabled and m.notifications.osc9,
            .osc99 = m.notifications.enabled and m.notifications.osc99,
            .osc777 = m.notifications.enabled and m.notifications.osc777,
            .progress_bar = m.notifications.enabled and m.notifications.progress_bar,
            .shell_integration = m.shell_integration.enabled,
            .kitty_graphics = m.graphics.enabled and m.graphics.kitty,
            .sixel = m.graphics.enabled and m.graphics.sixel,
            .color_scheme_reporting = m.theme.enabled and m.theme.color_scheme_reporting,
            .kitty_keyboard = m.kitty_keyboard.enabled,
            .osc52 = s.cfg.osc52,
        };
        s.term.graphics.max_bytes = @as(usize, @max(1, m.graphics.max_memory_mb)) << 20;
        if (!m.links.enabled) s.clearHover();
        if (!m.hints.enabled) s.exitUrlHints();
        if (!m.search.enabled and s.search.active) s.exitSearch(false);
        if (!m.vi_mode.enabled and s.vi_mode) {
            s.vi_mode = false;
            s.vi_select = false;
        }
        if (!m.command_palette.enabled and s.palette.active) s.palette.close();
        if (!m.command_palette.enabled and s.picker.isActive()) s.picker.close();
        if ((!m.mux.enabled or !m.mux.tabs) and s.rename_tab_active) s.closeRenameTab();
        if (!m.paste_guard.enabled and s.pending_paste_active) {
            s.pending_paste.clearRetainingCapacity();
            s.pending_paste_active = false;
        }
    }

    pub fn deinit(s: *State) void {
        core.hints.clearHits(s.gpa, &s.visible_hits);
        s.visible_hits.deinit(s.gpa);
        s.render_hints.deinit(s.gpa);
        s.palette.deinit(s.gpa);
        s.picker.deinit(s.gpa);
        s.editor.deinit(s.gpa);
        s.rename_tab_input.deinit(s.gpa);
        s.pending_paste.deinit(s.gpa);
        s.hovered_uri.deinit(s.gpa);
        s.search.deinit(s.gpa);
        s.parser.deinit();
        s.term.deinit();
    }

    pub fn activeMode(s: *const State) input.ModeMask {
        return .{
            .app_cursor = s.term.modes.app_cursor,
            .alt = s.term.alt_active,
            .vi = s.vi_mode,
            .search = s.search.active,
            .app_keypad = s.term.modes.app_keypad,
        };
    }

    /// Feeds PTY output into the terminal, keeping a scrolled-back view pinned to the same text.
    pub fn feed(s: *State, bytes: []const u8) void {
        const g = s.term.screen();
        const before = g.evicted + g.history();
        s.parser.feed(&s.term, bytes);
        const now = s.term.screen();
        if (s.offset > 0 and now == g) {
            const after = now.evicted + now.history();
            if (after >= before) {
                s.offset = @min(s.offset + @as(usize, @intCast(after - before)), now.history());
            } else {
                s.offset = @min(s.offset, now.history());
            }
        }
    }

    pub fn resize(s: *State, cols: usize, lines: usize) !bool {
        if (cols == s.term.main.cols and lines == s.term.main.lines) return false;
        try s.term.resize(cols, lines);
        s.selection = null;
        s.clearHover();
        s.exitUrlHints();
        s.offset = @min(s.offset, s.term.screen().history());
        return true;
    }

    pub fn clearHover(s: *State) void {
        s.hovered_url = null;
        s.hovered_uri.clearRetainingCapacity();
    }

    pub fn enterUrlHints(s: *State) void {
        s.enterHints(.urls);
    }

    pub fn enterHints(s: *State, mode: HintsMode) void {
        if (!s.cfg.modules.hints.enabled) return;
        const g = s.term.screen();
        const first_abs = g.history() - @min(s.offset, g.history());
        const filter: core.hints.Filter = if (mode == .urls) .urls_only else .all;
        const hm = s.cfg.modules.hints;
        const opts: core.hints.Options = .{
            .urls = hm.urls,
            .paths = hm.paths,
            .git_sha = hm.git_sha,
            .ips = hm.ips,
            .uuids = hm.uuids,
            .alphabet = hm.alphabet,
            .rules = hm.rules,
        };
        core.hints.collectWithOptions(s.gpa, &s.term, first_abs, g.lines, filter, opts, &s.visible_hits) catch return;
        if (s.visible_hits.items.len == 0) {
            s.exitUrlHints();
            return;
        }
        s.render_hints.clearRetainingCapacity();
        for (s.visible_hits.items) |h| {
            s.render_hints.append(s.gpa, .{ .label = h.label, .span = h.span }) catch break;
        }
        s.hints_active = true;
        s.hints_mode = mode;
        s.hints_gen +%= 1;
    }

    pub fn exitUrlHints(s: *State) void {
        if (!s.hints_active and s.render_hints.items.len == 0) return;
        s.hints_active = false;
        s.hints_mode = .off;
        core.hints.clearHits(s.gpa, &s.visible_hits);
        s.render_hints.clearRetainingCapacity();
        s.hints_gen +%= 1;
    }

    pub fn toggleTheme(s: *State, out: ?*Effects) void {
        const next_dark = !s.term.is_dark;
        s.setTheme(next_dark, out);
    }

    pub fn setTheme(s: *State, dark: bool, out: ?*Effects) void {
        const pal = if (dark) s.dark_palette else s.light_palette;
        s.term.base_colors = pal;
        s.term.colors = pal;
        s.term.palette_gen +%= 1;
        s.term.setColorScheme(dark);
        if (out) |fx| {
            if (s.term.reply.items.len > 0) {
                fx.appendWrite(s.term.reply.items);
                s.term.reply.clearRetainingCapacity();
            }
            fx.redraw = true;
        }
    }

    pub fn extractLastOutput(s: *State, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !bool {
        const g = s.term.screen();
        const rng = g.lastCommandOutputRange() orelse return false;
        try g.extractRangeText(&s.term.extras, rng[0], rng[1], gpa, out);
        return out.items.len > 0;
    }

    pub fn extractScrollback(s: *State, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !bool {
        const g = s.term.screen();
        if (g.len == 0) return false;
        try g.extractRangeText(&s.term.extras, 0, g.len, gpa, out);
        return out.items.len > 0;
    }

    /// Checks whether pasted text is safe to send immediately.
    /// Returns false if confirmation overlay was activated (unsafe multi-line paste without bracketed paste).
    pub fn submitPaste(s: *State, text: []const u8) bool {
        if (text.len == 0) return true;
        if (!s.cfg.modules.paste_guard.enabled or !s.cfg.modules.paste_guard.confirm_multiline or s.term.modes.bracketed_paste) return true;
        var newlines: usize = 0;
        for (text, 0..) |b, i| {
            if (b == '\n' or (b == '\r' and (i + 1 >= text.len or text[i + 1] != '\n'))) newlines += 1;
        }
        if (newlines == 0) return true;
        s.pending_paste.clearRetainingCapacity();
        s.pending_paste.appendSlice(s.gpa, text) catch return true;
        s.pending_paste_lines = newlines + 1;
        s.pending_paste_active = true;
        s.overlay_gen +%= 1;
        return false;
    }

    pub fn takePendingPaste(s: *State, gpa: std.mem.Allocator, flatten: bool, out: *std.ArrayList(u8)) !void {
        defer {
            s.pending_paste.clearRetainingCapacity();
            s.pending_paste_active = false;
            s.overlay_gen +%= 1;
        }
        const bracketed = s.term.modes.bracketed_paste;
        if (flatten) {
            var flat: std.ArrayList(u8) = .empty;
            defer flat.deinit(gpa);
            for (s.pending_paste.items, 0..) |b, i| {
                if (b == '\r') {
                    try flat.append(gpa, ' ');
                } else if (b == '\n') {
                    if (i == 0 or s.pending_paste.items[i - 1] != '\r') try flat.append(gpa, ' ');
                } else if (b != 0x1b) {
                    try flat.append(gpa, b);
                }
            }
            try formatPaste(gpa, flat.items, bracketed, out);
        } else {
            try formatPaste(gpa, s.pending_paste.items, bracketed, out);
        }
    }

    /// Tracks OSC 133 command start/finish timing and emits a notification summary when a slow command ends unfocused.
    pub fn pollCommandTiming(s: *State, now_ms: u64, cmd_started: bool, cmd_finished: bool) ?[2][]const u8 {
        if (!s.cfg.modules.notifications.enabled) return null;
        if (cmd_started) s.cmd_start_ms = now_ms;
        if (cmd_finished and s.cmd_start_ms > 0) {
            const elapsed_ms = now_ms -% s.cmd_start_ms;
            s.cmd_start_ms = 0;
            const threshold_ms: u64 = @as(u64, s.cfg.modules.notifications.long_command_sec) * 1000;
            const focus_ok = !s.cfg.modules.notifications.only_unfocused or !s.focused;
            if (focus_ok and elapsed_ms >= threshold_ms) {
                const secs = elapsed_ms / 1000;
                const body = if (s.term.last_exit_code) |code|
                    std.fmt.bufPrint(&s.notify_buf, "exit {d} after {d}s", .{ code, secs }) catch "command finished"
                else
                    std.fmt.bufPrint(&s.notify_buf, "finished after {d}s", .{secs}) catch "command finished";
                return .{ "Command finished", body };
            }
        }
        return null;
    }

    pub fn resetToBottom(s: *State) void {
        s.cursor_on = true;
        s.offset = 0;
        s.selection = null;
    }

    pub fn scroll(s: *State, delta: i64) void {
        const h: i64 = @intCast(s.term.screen().history());
        const next: usize = @intCast(std.math.clamp(@as(i64, @intCast(s.offset)) + delta, 0, h));
        if (next != s.offset) s.clearHover();
        s.offset = next;
    }

    /// Scrolls so that `row_id` (absolute `evicted + index`) is visible inside the viewport.
    pub fn scrollToRow(s: *State, row_id: u64) void {
        const g = s.term.screen();
        const min_id = g.evicted;
        const max_id = g.evicted + g.len -| 1;
        const clamped = std.math.clamp(row_id, min_id, max_id);
        const first_abs = g.history() - @min(s.offset, g.history());
        const target_abs: usize = @intCast(clamped - g.evicted);
        if (target_abs < first_abs) {
            s.offset = @min(g.history() - target_abs, g.history());
        } else if (target_abs >= first_abs + g.lines) {
            const new_first = target_abs - (g.lines - 1);
            s.offset = g.history() -| new_first;
        }
    }

    /// Jumps to the previous or next shell prompt marked by OSC 133 A.
    pub fn scrollPrompt(s: *State, forward: bool) void {
        const g = s.term.screen();
        const cur_first = g.history() - @min(s.offset, g.history());
        const from_abs = if (s.vi_mode)
            @as(usize, @intCast(std.math.clamp(s.vi_pos.row -| g.evicted, 0, g.len -| 1)))
        else
            cur_first + (if (forward) 0 else @min(s.term.cur.pos.y, g.lines -| 1));
        const hit = g.findPrompt(from_abs, forward) orelse return;
        const target_id = g.evicted + hit;
        if (s.vi_mode) s.vi_pos = .{ .row = target_id, .x = 0 };
        s.scrollToRow(target_id);
    }

    pub fn openRenameTab(s: *State, initial: ?[]const u8) void {
        s.rename_tab_active = true;
        s.rename_tab_input.clearRetainingCapacity();
        if (initial) |txt| {
            const n = @min(txt.len, 120);
            s.rename_tab_input.appendSlice(s.gpa, txt[0..n]) catch {};
        }
        s.overlay_gen +%= 1;
    }

    pub fn closeRenameTab(s: *State) void {
        if (!s.rename_tab_active and s.rename_tab_input.items.len == 0) return;
        s.rename_tab_active = false;
        s.rename_tab_input.clearRetainingCapacity();
        s.overlay_gen +%= 1;
    }

    pub fn toggleVi(s: *State) void {
        s.vi_mode = !s.vi_mode;
        s.vi_select = false;
        if (s.vi_mode) {
            const g = s.term.screen();
            const first = g.history() - @min(s.offset, g.history());
            const y = if (s.offset == 0) s.term.cur.pos.y else g.lines / 2;
            s.vi_pos = .{ .row = g.evicted + first + y, .x = @min(s.term.cur.pos.x, g.cols - 1) };
        } else {
            s.selection = null;
        }
    }

    pub fn enterSearch(s: *State, dir: SearchDir) void {
        s.search.active = true;
        s.search.direction = dir;
        s.search.query.clearRetainingCapacity();
        s.search.matches.clearRetainingCapacity();
        s.search.current = null;
        s.search.gen +%= 1;
    }

    pub fn exitSearch(s: *State, keep_pos: bool) void {
        if (!keep_pos) {
            s.search.clear();
            return;
        }
        if (s.search.focused()) |m| {
            s.scrollToRow(m.row);
            if (s.vi_mode) s.vi_pos = .{ .row = m.row, .x = m.start_x };
        }
        s.search.active = false;
        s.search.gen +%= 1;
    }

    /// Returns true if rendering should be delayed for synchronized output (DEC 2026).
    pub fn syncWait(s: *State, now_ms: u64) bool {
        if (!s.term.modes.sync) {
            s.sync_since_ms = 0;
            return false;
        }
        if (s.sync_since_ms == 0) s.sync_since_ms = now_ms;
        return (now_ms -% s.sync_since_ms) < 150;
    }

    pub fn pointAt(s: *State, cell_x: usize, cell_y: usize) Point {
        const g = s.term.screen();
        const cx = @min(cell_x, g.cols - 1);
        const cy = @min(cell_y, g.lines - 1);
        return .{ .row = g.evicted + g.history() - @min(s.offset, g.history()) + cy, .x = cx };
    }

    pub fn perform(s: *State, act: input.Action, out: *Effects) void {
        const page: i64 = @intCast(s.term.main.lines);
        switch (act) {
            .none, .receive_char => {},
            .copy => out.copy = true,
            .paste => out.paste = true,
            .paste_selection => if (s.cfg.modules.primary_selection.enabled) {
                out.primary_paste = true;
            },
            .scroll_page_up => {
                s.scroll(page);
                out.redraw = true;
            },
            .scroll_page_down => {
                s.scroll(-page);
                out.redraw = true;
            },
            .scroll_half_up => {
                s.scroll(@divTrunc(page, 2));
                out.redraw = true;
            },
            .scroll_half_down => {
                s.scroll(-@divTrunc(page, 2));
                out.redraw = true;
            },
            .scroll_line_up => {
                s.scroll(1);
                out.redraw = true;
            },
            .scroll_line_down => {
                s.scroll(-1);
                out.redraw = true;
            },
            .scroll_top => {
                s.scroll(std.math.maxInt(i32));
                out.redraw = true;
            },
            .scroll_bottom => {
                s.scroll(std.math.minInt(i32));
                out.redraw = true;
            },
            .scroll_prev_prompt => if (s.cfg.modules.shell_integration.enabled and s.cfg.modules.shell_integration.prompt_jumps) {
                s.scrollPrompt(false);
                out.redraw = true;
            },
            .scroll_next_prompt => if (s.cfg.modules.shell_integration.enabled and s.cfg.modules.shell_integration.prompt_jumps) {
                s.scrollPrompt(true);
                out.redraw = true;
            },
            .clear_history => {
                s.term.main.clearHistory();
                s.offset = 0;
                out.redraw = true;
            },
            .clear_selection => {
                s.selection = null;
                out.redraw = true;
            },
            .toggle_vi_mode => if (s.cfg.modules.vi_mode.enabled) {
                s.toggleVi();
                out.redraw = true;
            },
            .search_forward => if (s.cfg.modules.search.enabled) {
                s.enterSearch(.forward);
                out.redraw = true;
            },
            .search_backward => if (s.cfg.modules.search.enabled) {
                s.enterSearch(.backward);
                out.redraw = true;
            },
            .show_urls => if (s.cfg.modules.hints.enabled) {
                s.enterHints(.urls);
                out.redraw = true;
            },
            .quick_select => if (s.cfg.modules.hints.enabled) {
                s.enterHints(.quick_select);
                out.redraw = true;
            },
            .command_palette => if (s.cfg.modules.command_palette.enabled) {
                s.palette.open(s.gpa);
                s.overlay_gen +%= 1;
                out.redraw = true;
            },
            .copy_last_output => if (s.cfg.modules.shell_integration.enabled and s.cfg.modules.shell_integration.copy_last_output) {
                out.copy_last_output = true;
            },
            .pipe_last_output => if (s.cfg.modules.shell_integration.enabled and s.cfg.modules.shell_integration.copy_last_output) {
                out.pipe_last_output = true;
            },
            .pipe_scrollback => out.pipe_scrollback = true,
            .new_tab => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.tabs) {
                out.new_tab = true;
            },
            .close_pane => out.close_pane = true,
            .next_tab => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.tabs) {
                out.next_tab = true;
            },
            .prev_tab => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.tabs) {
                out.prev_tab = true;
            },
            .split_horizontal => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.split_horizontal = true;
            },
            .split_vertical => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.split_vertical = true;
            },
            .focus_pane_left => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.focus_pane = .left;
            },
            .focus_pane_right => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.focus_pane = .right;
            },
            .focus_pane_up => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.focus_pane = .up;
            },
            .focus_pane_down => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.focus_pane = .down;
            },
            .resize_pane_left => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.resize_pane = .left;
            },
            .resize_pane_right => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.resize_pane = .right;
            },
            .resize_pane_up => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.resize_pane = .up;
            },
            .resize_pane_down => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.resize_pane = .down;
            },
            .rename_tab => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.tabs) {
                out.rename_tab_open = true;
            },
            .toggle_pin_tab => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.tabs) {
                out.toggle_pin_tab = true;
            },
            .move_tab_left => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.tabs) {
                out.move_tab_delta = -1;
            },
            .move_tab_right => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.tabs) {
                out.move_tab_delta = 1;
            },
            .toggle_pane_zoom => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.splits) {
                out.toggle_pane_zoom = true;
            },
            .toggle_broadcast_input => out.toggle_broadcast_input = true,
            .toggle_theme => if (s.cfg.modules.theme.enabled) {
                out.toggle_theme = true;
            },
            .choose_theme => if (s.cfg.modules.theme.enabled) {
                out.choose_theme_open = true;
            },
            .new_tab_profile => if (s.cfg.modules.mux.enabled and s.cfg.modules.mux.tabs) {
                out.profile_picker_open = true;
                out.profile_picker_window = false;
            },
            .new_window_profile => {
                out.profile_picker_open = true;
                out.profile_picker_window = true;
            },
            .config_editor => out.config_editor_open = true,
            .reload_config => out.reload_config = true,
            .opacity_up => if (s.cfg.modules.appearance.enabled) {
                out.opacity_delta = 0.05;
            },
            .opacity_down => if (s.cfg.modules.appearance.enabled) {
                out.opacity_delta = -0.05;
            },
            .opacity_reset => if (s.cfg.modules.appearance.enabled) {
                out.opacity_reset = true;
            },
            .font_bigger => out.font_size = s.font_size + 1,
            .font_smaller => out.font_size = s.font_size - 1,
            .font_reset => out.font_size = s.cfg.font_size,
            .fullscreen => out.fullscreen = true,
            .maximize => out.maximize = true,
            .minimize => out.minimize = true,
            .new_window => out.new_window = true,
            .save_session => out.save_session = true,
            .restore_session => out.restore_session = true,
            .detach_session => out.detach_session = true,
            .quit => out.quit = true,
            .chars => |bytes| {
                out.appendWrite(bytes);
                s.resetToBottom();
                out.redraw = true;
            },
            .command => |argv| out.command = argv,
        }
    }

    fn handleSearchKey(s: *State, key: input.Key, text_cp: ?u21, mods: input.Mods, kind: input.KeyEventKind, out: *Effects) void {
        if (kind == .release) return;
        const g = s.term.screen();
        const focus_row = g.evicted + g.history() - @min(s.offset, g.history()) + g.lines / 2;
        switch (key) {
            .escape => s.exitSearch(false),
            .enter => if (mods.shift) {
                if (s.search.step(false)) |m| s.scrollToRow(m.row);
            } else {
                s.exitSearch(true);
            },
            .backspace => {
                s.search.popChar();
                s.updateSearch(focus_row);
                if (s.search.focused()) |m| s.scrollToRow(m.row);
            },
            .char('R') => if (mods.ctrl) {
                if (s.search.step(false)) |m| s.scrollToRow(m.row);
            } else if (text_cp) |cp| s.appendSearchChar(cp, focus_row),
            .char('S') => if (mods.ctrl) {
                if (s.search.step(true)) |m| s.scrollToRow(m.row);
            } else if (text_cp) |cp| s.appendSearchChar(cp, focus_row),
            .char('N') => if (mods.ctrl) {
                if (s.search.step(true)) |m| s.scrollToRow(m.row);
            } else if (text_cp) |cp| s.appendSearchChar(cp, focus_row),
            .char('P') => if (mods.ctrl) {
                if (s.search.step(false)) |m| s.scrollToRow(m.row);
            } else if (text_cp) |cp| s.appendSearchChar(cp, focus_row),
            else => if (!mods.ctrl and !mods.alt and !mods.super) {
                if (text_cp) |cp| s.appendSearchChar(cp, focus_row);
            },
        }
        out.redraw = true;
    }

    fn updateSearch(s: *State, focus_row: u64) void {
        s.search.regex = s.cfg.modules.search.regex;
        s.search.smart_case = s.cfg.modules.search.smart_case;
        s.search.update(s.gpa, s.term.screen(), focus_row);
    }

    fn appendSearchChar(s: *State, cp: u21, focus_row: u64) void {
        if (cp < 0x20 or cp == 0x7f) return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        for (buf[0..n]) |b| s.search.pushByte(s.gpa, b) catch return;
        s.updateSearch(focus_row);
        if (s.search.focused()) |m| s.scrollToRow(m.row);
    }

    fn handleViKey(s: *State, key: input.Key, mods: input.Mods, kind: input.KeyEventKind, out: *Effects) bool {
        if (kind == .release) return true;
        const g = s.term.screen();
        const min_row = g.evicted;
        const max_row = g.evicted + g.len -| 1;
        var moved = false;
        switch (key) {
            .escape, .char('Q') => {
                s.vi_mode = false;
                s.vi_select = false;
                s.selection = null;
                out.redraw = true;
                return true;
            },
            .char('H'), .left => {
                s.vi_pos.x -|= 1;
                moved = true;
            },
            .char('L'), .right => {
                s.vi_pos.x = @min(s.vi_pos.x + 1, g.cols - 1);
                moved = true;
            },
            .char('K'), .up => {
                s.vi_pos.row = @max(s.vi_pos.row -| 1, min_row);
                moved = true;
            },
            .char('J'), .down => {
                s.vi_pos.row = @min(s.vi_pos.row + 1, max_row);
                moved = true;
            },
            .char('0'), .home => {
                s.vi_pos.x = 0;
                moved = true;
            },
            .char('$'), .end => {
                s.vi_pos.x = g.cols - 1;
                moved = true;
            },
            .char('4') => if (mods.shift) {
                s.vi_pos.x = g.cols - 1;
                moved = true;
            } else return false,
            .char('G') => {
                s.vi_pos.row = if (mods.shift) max_row else min_row;
                moved = true;
            },
            .char('U') => if (mods.ctrl) {
                s.vi_pos.row = @max(s.vi_pos.row -| @divTrunc(g.lines, 2), min_row);
                moved = true;
            },
            .char('D') => if (mods.ctrl) {
                s.vi_pos.row = @min(s.vi_pos.row + @divTrunc(g.lines, 2), max_row);
                moved = true;
            },
            .char('V') => {
                s.vi_select = !s.vi_select;
                if (s.vi_select) {
                    s.selection = .init(g, if (mods.shift) .line else .simple, s.vi_pos, s.cfg.separators);
                } else {
                    s.selection = null;
                }
            },
            .char('Y') => {
                if (s.selection != null) out.copy = true;
                s.vi_select = false;
                s.vi_mode = false;
            },
            .char('/') => {
                s.enterSearch(if (mods.shift) .backward else .forward);
            },
            .char('N') => {
                if (s.search.step(!mods.shift)) |m| {
                    s.vi_pos = .{ .row = m.row, .x = m.start_x };
                    moved = true;
                }
            },
            .char('Z') => if (mods.ctrl) s.scrollPrompt(false),
            else => return false,
        }
        if (moved) {
            s.scrollToRow(s.vi_pos.row);
            if (s.vi_select) if (s.selection) |*sel| {
                sel.update(g, s.vi_pos, s.cfg.separators);
            };
        }
        out.redraw = true;
        return true;
    }

    pub fn keyEvent(
        s: *State,
        key: input.Key,
        text_cp: ?u21,
        mods: input.Mods,
        kind: input.KeyEventKind,
        out: *Effects,
    ) void {
        if (s.pending_paste_active) {
            if (kind == .release) return;
            switch (key) {
                .escape, .char('N') => {
                    s.pending_paste.clearRetainingCapacity();
                    s.pending_paste_active = false;
                    s.overlay_gen +%= 1;
                },
                .enter, .char('Y') => out.confirm_paste_raw = true,
                .char('S') => out.confirm_paste_flat = true,
                else => {},
            }
            out.redraw = true;
            return;
        }

        if (s.editor.active) {
            const res = s.editor.handleKey(s.gpa, key, text_cp, mods, kind);
            out.config_editor_preview = res.preview;
            out.config_editor_validate = res.validate;
            out.config_editor_save = res.save;
            out.config_editor_revert = res.revert;
            out.redraw = res.redraw;
            s.overlay_gen +%= 1;
            return;
        }

        if (s.rename_tab_active) {
            if (kind == .release) return;
            switch (key) {
                .escape => s.closeRenameTab(),
                .enter => {
                    out.rename_tab_commit = true;
                    out.setRenameTab(s.rename_tab_input.items);
                    s.closeRenameTab();
                },
                .backspace => {
                    if (s.rename_tab_input.items.len > 0) {
                        var i = s.rename_tab_input.items.len - 1;
                        while (i > 0 and (s.rename_tab_input.items[i] & 0xc0) == 0x80) i -= 1;
                        s.rename_tab_input.items.len = i;
                        s.overlay_gen +%= 1;
                    }
                },
                else => if (!mods.ctrl and !mods.alt and !mods.super) {
                    if (text_cp) |cp| if (cp >= 0x20 and cp != 0x7f) {
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &buf) catch return;
                        if (s.rename_tab_input.items.len + n <= 120) {
                            s.rename_tab_input.appendSlice(s.gpa, buf[0..n]) catch {};
                            s.overlay_gen +%= 1;
                        }
                    };
                },
            }
            out.redraw = true;
            return;
        }

        if (s.palette.active) {
            if (kind == .release) return;
            switch (key) {
                .escape => s.palette.close(),
                .enter => {
                    const act = s.palette.selectedAction();
                    s.palette.close();
                    if (act) |a| s.perform(a, out);
                },
                .up => s.palette.move(-1),
                .down => s.palette.move(1),
                .backspace => s.palette.popChar(s.gpa),
                .char('N') => if (mods.ctrl) s.palette.move(1) else if (text_cp) |cp| s.palette.pushChar(s.gpa, cp),
                .char('P') => if (mods.ctrl) s.palette.move(-1) else if (text_cp) |cp| s.palette.pushChar(s.gpa, cp),
                else => if (!mods.ctrl and !mods.alt and !mods.super) {
                    if (text_cp) |cp| s.palette.pushChar(s.gpa, cp);
                },
            }
            s.overlay_gen +%= 1;
            out.redraw = true;
            return;
        }

        if (s.picker.isActive()) {
            if (kind == .release) return;
            const mode = s.picker.mode;
            var changed = false;
            switch (key) {
                .escape => {
                    if (mode == .theme) out.theme_revert = true;
                    s.picker.close();
                },
                .enter => {
                    if (s.picker.selectedId()) |id| {
                        switch (mode) {
                            .theme => out.setThemeApply(id),
                            .profile_tab => out.setProfileLaunch(id, mods.shift),
                            .profile_window => out.setProfileLaunch(id, true),
                            .none => {},
                        }
                    } else if (mode == .theme) {
                        out.theme_revert = true;
                    }
                    s.picker.close();
                },
                .up => {
                    s.picker.move(-1);
                    changed = true;
                },
                .down => {
                    s.picker.move(1);
                    changed = true;
                },
                .backspace => {
                    s.picker.popChar(s.gpa);
                    changed = true;
                },
                .char('N') => if (mods.ctrl) {
                    s.picker.move(1);
                    changed = true;
                } else if (text_cp) |cp| {
                    s.picker.pushChar(s.gpa, cp);
                    changed = true;
                },
                .char('P') => if (mods.ctrl) {
                    s.picker.move(-1);
                    changed = true;
                } else if (text_cp) |cp| {
                    s.picker.pushChar(s.gpa, cp);
                    changed = true;
                },
                else => if (!mods.ctrl and !mods.alt and !mods.super) {
                    if (text_cp) |cp| {
                        s.picker.pushChar(s.gpa, cp);
                        changed = true;
                    }
                },
            }
            if (changed and mode == .theme) {
                if (s.picker.selectedId()) |id| out.setThemePreview(id);
            }
            s.overlay_gen +%= 1;
            out.redraw = true;
            return;
        }

        if (s.hints_active) {
            if (kind == .release) return;
            if (key == .escape) {
                s.exitUrlHints();
                out.redraw = true;
                return;
            }
            const ch: ?u8 = if (text_cp) |cp|
                (if (cp < 128) std.ascii.toLower(@intCast(cp)) else null)
            else blk: {
                const raw = @backingInt(key);
                break :blk if (raw < 128) std.ascii.toLower(@intCast(raw)) else null;
            };
            if (ch) |label| {
                for (s.visible_hits.items) |hit| {
                    if (hit.label == label) {
                        if (s.hints_mode == .urls) {
                            out.setOpenUrl(hit.text);
                        } else if (hit.kind == .custom and !mods.shift) {
                            switch (hit.action) {
                                .copy => out.setCopyText(hit.text),
                                .open => {
                                    if (core.url.isAllowedScheme(hit.text)) out.setOpenUrl(hit.text) else out.setOpenPath(hit.text);
                                },
                                .command => out.setHintCommand(hit.command, hit.text),
                            }
                        } else if (mods.ctrl) {
                            switch (hit.kind) {
                                .url => out.setOpenUrl(hit.text),
                                .path => out.setOpenPath(hit.text),
                                else => out.setCopyText(hit.text),
                            }
                        } else if (mods.shift) {
                            out.appendWrite(hit.text);
                        } else {
                            out.setCopyText(hit.text);
                        }
                        s.exitUrlHints();
                        out.redraw = true;
                        return;
                    }
                }
            }
            s.exitUrlHints();
            out.redraw = true;
            return;
        }

        if (s.search.active) {
            s.handleSearchKey(key, text_cp, mods, kind, out);
            return;
        }

        if (kind != .release) {
            if (s.cfg.action(key, mods, s.activeMode())) |act| {
                if (act != .receive_char) {
                    s.perform(act, out);
                    return;
                }
            }
        }

        if (s.vi_mode and s.handleViKey(key, mods, kind, out)) return;

        const kitty_flags: u8 = if (s.term.features.kitty_keyboard) s.term.keyboardFlags() else 0;
        var buf: [64]u8 = undefined;
        if (input.encodeKeyKitty(&buf, key, text_cp, mods, kind, s.term.modes.app_cursor, kitty_flags)) |seq| {
            out.appendWrite(seq);
            if (kind != .release) s.resetToBottom();
            out.redraw = true;
            return;
        }

        if (kind == .release) return;
        out.unhandled = true;
    }

    pub fn handleEditorMouse(
        s: *State,
        px: i32,
        py: i32,
        area_x: i32,
        area_y: i32,
        area_w: i32,
        area_h: i32,
        cell_w: u32,
        cell_h: u32,
        out: *Effects,
    ) void {
        const res = s.editor.handleMouse(s.gpa, px, py, area_x, area_y, area_w, area_h, cell_w, cell_h);
        out.config_editor_preview = res.preview;
        out.config_editor_validate = res.validate;
        out.config_editor_save = res.save;
        out.config_editor_revert = res.revert;
        out.redraw = res.redraw;
        s.overlay_gen +%= 1;
    }

    pub fn handleEditorWheel(s: *State, delta_lines: i32, vis_rows: usize, out: *Effects) void {
        const res = s.editor.handleWheel(delta_lines, vis_rows);
        out.redraw = res.redraw;
        s.overlay_gen +%= 1;
    }

    pub fn mouseEvent(
        s: *State,
        kind: MouseEventKind,
        button: u8,
        cell_x: usize,
        cell_y: usize,
        px: i32,
        py: i32,
        win_h: i32,
        now_ms: u64,
        dbl_ms: u64,
        mods: input.Mods,
        out: *Effects,
    ) void {
        const at = [2]usize{
            @min(cell_x, s.term.main.cols - 1),
            @min(cell_y, s.term.main.lines - 1),
        };
        switch (kind) {
            .press => {
                if (button <= 2) {
                    if (s.cfg.mouseAction(@enumFromInt(button), mods, s.activeMode())) |act| {
                        s.perform(act, out);
                        return;
                    }
                }
                if (s.reportMouse(button, at, .press, mods, out)) {
                    s.held = button;
                    return;
                }
                if (button == 0) {
                    s.selectStart(px, py, at, now_ms, dbl_ms, mods, out);
                } else if (button == 1 and s.cfg.modules.primary_selection.enabled and s.cfg.modules.primary_selection.middle_click_paste) {
                    out.primary_paste = true;
                }
            },
            .release => {
                if (s.held) |b| {
                    s.held = null;
                    _ = s.reportMouse(b, at, .release, mods, out);
                    return;
                }
                if (!s.selecting) return;
                s.selecting = false;
                if (s.cfg.modules.links.enabled and s.cfg.modules.links.direct_click and s.selection == null and s.clicks == 1 and s.press_focused and !s.press_had_selection) {
                    if (s.press_url_span) |ps| {
                        const p = s.pointAt(at[0], at[1]);
                        var uri_tmp: std.ArrayList(u8) = .empty;
                        defer uri_tmp.deinit(s.gpa);
                        if (core.url.detectAt(s.gpa, &s.term, p, &uri_tmp)) |rel_span| {
                            if (ps.contains(p.row, p.x) and std.meta.eql(ps, rel_span) and core.url.isAllowedScheme(uri_tmp.items)) {
                                out.setOpenUrl(uri_tmp.items);
                            }
                        }
                    }
                }
                s.press_url_span = null;
                if (s.selection != null) {
                    if (s.cfg.modules.primary_selection.enabled and s.cfg.modules.primary_selection.copy_on_select) out.primary_copy = true;
                    if (s.cfg.copy_on_select) out.copy = true;
                }
            },
            .motion => {
                if (!s.selecting) {
                    if (s.reportMouse(s.held orelse 3, at, .motion, mods, out)) {
                        if (s.hovered_url != null) {
                            s.clearHover();
                            out.redraw = true;
                        }
                        return;
                    }
                    if (!s.cfg.modules.links.enabled or !s.cfg.modules.links.underline_on_hover) {
                        if (s.hovered_url != null) {
                            s.clearHover();
                            out.redraw = true;
                        }
                        return;
                    }
                    const p = s.pointAt(at[0], at[1]);
                    const new_span = core.url.detectAt(s.gpa, &s.term, p, &s.hovered_uri);
                    if (!std.meta.eql(new_span, s.hovered_url)) {
                        s.hovered_url = new_span;
                        out.redraw = true;
                    }
                    return;
                }
                if (py < 0) s.scroll(1);
                if (py >= win_h) s.scroll(-1);
                const p = s.pointAt(at[0], at[1]);
                if (s.selection) |*sel| {
                    sel.update(s.term.screen(), p, s.cfg.separators);
                } else {
                    const anchor = s.pointAt(
                        @min(s.click_cell[0], s.term.main.cols - 1),
                        @min(s.click_cell[1], s.term.main.lines - 1),
                    );
                    if (std.meta.eql(anchor, p)) return;
                    s.selection = .init(s.term.screen(), if (mods.ctrl) .block else .simple, anchor, s.cfg.separators);
                    s.selection.?.update(s.term.screen(), p, s.cfg.separators);
                }
                out.redraw = true;
            },
        }
    }

    fn reportMouse(s: *State, button: u8, at: [2]usize, kind: input.MouseKind, mods: input.Mods, out: *Effects) bool {
        if (mods.shift) return false;
        const m = s.term.modes;
        if (m.mouse == .off) return false;
        if (kind == .motion) {
            if (m.mouse == .click or (m.mouse == .drag and button == 3)) return true;
            if (std.meta.eql(at, s.reported)) return true;
        }
        s.reported = at;
        var buf: [32]u8 = undefined;
        if (input.encodeMouse(&buf, button, at[0], at[1], kind, mods, m.mouse_sgr)) |seq| out.appendWrite(seq);
        return true;
    }

    fn selectStart(s: *State, px: i32, py: i32, at: [2]usize, now_ms: u64, dbl_ms: u64, mods: input.Mods, out: *Effects) void {
        const near = @abs(px - s.click_px[0]) < 5 and @abs(py - s.click_px[1]) < 5;
        const quick = now_ms -% s.click_time_ms < dbl_ms;
        s.clicks = if (near and quick) s.clicks % 3 + 1 else 1;
        s.click_time_ms = now_ms;
        s.click_px = .{ px, py };
        s.click_cell = at;
        s.press_focused = s.focused;
        s.press_had_selection = s.selection != null;
        s.press_url_span = null;

        const p = s.pointAt(at[0], at[1]);
        var url_span: ?core.url.Span = null;
        var uri_tmp: std.ArrayList(u8) = .empty;
        defer uri_tmp.deinit(s.gpa);
        if (s.cfg.modules.links.enabled) {
            url_span = core.url.detectAt(s.gpa, &s.term, p, &uri_tmp);
            if (mods.ctrl and s.clicks == 1 and s.cfg.modules.links.ctrl_click) {
                if (url_span != null and core.url.isAllowedScheme(uri_tmp.items)) {
                    out.setOpenUrl(uri_tmp.items);
                    s.selecting = false;
                    return;
                }
            }
        }

        s.press_url_span = url_span;
        s.selecting = true;
        out.redraw = true;
        if (mods.shift and s.selection != null) {
            s.selection.?.update(s.term.screen(), p, s.cfg.separators);
            return;
        }
        s.selection = if (s.clicks == 1) null else .init(s.term.screen(), if (s.clicks == 2) .word else .line, p, s.cfg.separators);
    }

    pub fn wheelEvent(s: *State, delta_lines: i32, cell_x: usize, cell_y: usize, mods: input.Mods, out: *Effects) void {
        if (delta_lines == 0) return;
        const m = s.term.modes;
        const tracked = m.mouse != .off and !mods.shift;
        if (tracked) {
            const at = [2]usize{ @min(cell_x, s.term.main.cols - 1), @min(cell_y, s.term.main.lines - 1) };
            for (0..@abs(delta_lines)) |_| {
                _ = s.reportMouse(if (delta_lines > 0) 64 else 65, at, .press, mods, out);
            }
        } else if (s.term.alt_active and m.alt_scroll and !mods.shift) {
            const seq = if (m.app_cursor)
                (if (delta_lines > 0) "\x1bOA" else "\x1bOB")
            else
                (if (delta_lines > 0) "\x1b[A" else "\x1b[B");
            for (0..@abs(delta_lines)) |_| out.appendWrite(seq);
        } else {
            s.scroll(delta_lines);
            out.redraw = true;
        }
    }

    pub fn copySelection(s: *State, gpa: std.mem.Allocator, crlf: bool, out: *std.ArrayList(u8)) !bool {
        const sel = s.selection orelse return false;
        var tmp: std.ArrayList(u8) = .empty;
        defer tmp.deinit(gpa);
        try sel.text(gpa, s.term.screen(), &s.term.extras, &tmp);
        if (tmp.items.len == 0) return false;
        if (!crlf) {
            try out.appendSlice(gpa, tmp.items);
            return true;
        }
        for (tmp.items) |b| {
            if (b == '\n') try out.append(gpa, '\r');
            try out.append(gpa, b);
        }
        return true;
    }

    pub fn formatPaste(gpa: std.mem.Allocator, text: []const u8, bracketed: bool, out: *std.ArrayList(u8)) !void {
        if (bracketed) try out.appendSlice(gpa, "\x1b[200~");
        for (text, 0..) |b, i| {
            if (b == 0x1b or (b == '\n' and i > 0 and text[i - 1] == '\r')) continue;
            try out.append(gpa, if (b == '\n') '\r' else b);
        }
        if (bracketed) try out.appendSlice(gpa, "\x1b[201~");
    }

    /// Formats an OSC 52 clipboard query response (`ESC ] 52 ; c ; <base64> BEL`), capped at 1 MiB.
    pub fn formatOsc52Reply(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
        const capped = text[0..@min(text.len, 1 << 20)];
        const enc_len = std.base64.standard.Encoder.calcSize(capped.len);
        const prefix = "\x1b]52;c;";
        const out = try gpa.alloc(u8, prefix.len + enc_len + 1);
        @memcpy(out[0..prefix.len], prefix);
        _ = std.base64.standard.Encoder.encode(out[prefix.len .. prefix.len + enc_len], capped);
        out[prefix.len + enc_len] = 0x07;
        return out;
    }

    pub fn frame(s: *State, pad_x: i32, pad_y: i32) render.Frame {
        const style = s.term.cursor_style orelse s.cfg.cursor;
        var status: ?[]const u8 = null;
        if (s.hints_active) {
            const label = if (s.hints_mode == .urls) "URL hints" else "QuickSelect (key=copy, Shift=paste, Ctrl=open)";
            status = std.fmt.bufPrint(&s.status_buf, "{s}: {d} found, Esc to cancel", .{ label, s.render_hints.items.len }) catch null;
        } else if (s.search.active) {
            const prefix: u8 = if (s.search.direction == .backward) '?' else '/';
            const idx = if (s.search.current) |c| c + 1 else 0;
            status = std.fmt.bufPrint(&s.status_buf, "{c}{s}  [{d}/{d}]", .{
                prefix,
                s.search.query.items,
                idx,
                s.search.matches.items.len,
            }) catch null;
        } else if (s.vi_mode) {
            const mode_name = if (s.vi_select) "VISUAL" else "VI";
            status = std.fmt.bufPrint(&s.status_buf, "-- {s} --  {d}:{d}", .{
                mode_name,
                s.vi_pos.row,
                s.vi_pos.x,
            }) catch null;
        }

        var ov: ?*const render.Overlay = null;
        if (s.pending_paste_active) {
            const title = std.fmt.bufPrint(&s.overlay_title_buf, "Unsafe multi-line paste ({d} lines)", .{s.pending_paste_lines}) catch "Unsafe paste";
            s.overlay_items_buf[0] = .{ .label = "Paste as-is", .shortcut = "Enter / Y", .selected = true };
            s.overlay_items_buf[1] = .{ .label = "Flatten newlines to spaces", .shortcut = "S", .selected = false };
            s.overlay_items_buf[2] = .{ .label = "Cancel", .shortcut = "Esc / N", .selected = false };
            const preview_len = @min(s.pending_paste.items.len, 60);
            var plen: usize = 0;
            for (s.pending_paste.items[0..preview_len]) |b| {
                s.overlay_prompt_buf[plen] = if (b == '\n' or b == '\r') ' ' else b;
                plen += 1;
            }
            s.overlay_buf = .{
                .title = title,
                .prompt = s.overlay_prompt_buf[0..plen],
                .items = s.overlay_items_buf[0..3],
                .footer = "Bracketed paste is OFF for this program",
            };
            ov = &s.overlay_buf;
        } else if (s.rename_tab_active) {
            const prompt = std.fmt.bufPrint(&s.overlay_prompt_buf, "> {s}", .{s.rename_tab_input.items}) catch "> ";
            s.overlay_buf = .{
                .title = "Rename Tab",
                .prompt = prompt,
                .items = &.{},
                .footer = "Enter apply  Empty resets title  Esc cancel",
            };
            ov = &s.overlay_buf;
        } else if (s.palette.active) {
            const prompt = std.fmt.bufPrint(&s.overlay_prompt_buf, "> {s}", .{s.palette.query.items}) catch "> ";
            const max_items = @min(s.overlay_items_buf.len, s.cfg.modules.command_palette.max_items);
            const vis = s.palette.fillItems(s.overlay_items_buf[0..max_items]);
            s.overlay_buf = .{
                .title = "Command Palette",
                .prompt = prompt,
                .items = vis,
                .footer = "Up/Down select  Enter run  Esc close",
            };
            ov = &s.overlay_buf;
        } else if (s.picker.isActive()) {
            const prompt = std.fmt.bufPrint(&s.overlay_prompt_buf, "> {s}", .{s.picker.query.items}) catch "> ";
            const max_items = @min(s.overlay_items_buf.len, s.cfg.modules.command_palette.max_items);
            const vis = s.picker.fillItems(s.overlay_items_buf[0..max_items]);
            s.overlay_buf = .{
                .title = switch (s.picker.mode) {
                    .theme => "Switch Theme",
                    .profile_tab => "New Tab from Profile",
                    .profile_window => "New Window from Profile",
                    .none => "",
                },
                .prompt = prompt,
                .items = vis,
                .footer = switch (s.picker.mode) {
                    .theme => "Up/Down preview  Enter apply  Esc revert",
                    .profile_tab => "Enter tab  Shift+Enter window  Esc close",
                    .profile_window => "Enter open window  Esc close",
                    .none => "",
                },
            };
            ov = &s.overlay_buf;
        }

        const bd = s.cfg.modules.boxdraw;
        return .{
            .offset = s.offset,
            .focused = s.focused,
            .cursor = style,
            .cursor_on = s.cursor_on or !style.blink,
            .unfocused_hollow = s.cfg.unfocused_hollow,
            .selection = s.selection,
            .pad_x = pad_x,
            .pad_y = pad_y,
            .vi_cursor = if (s.vi_mode) s.vi_pos else null,
            .search = if (s.search.matches.items.len > 0 or s.search.active) &s.search else null,
            .hovered_url = if (s.cfg.modules.links.enabled and s.cfg.modules.links.underline_on_hover) s.hovered_url else null,
            .url_hints = if (s.hints_active) s.render_hints.items else &.{},
            .hints_gen = s.hints_gen,
            .status_bar = status,
            .progress = if (s.cfg.modules.notifications.enabled and s.cfg.modules.notifications.progress_bar) s.term.progress else .{},
            .overlay = ov,
            .overlay_gen = s.overlay_gen,
            .config_editor = if (s.editor.active) blk: {
                s.editor_view_buf = s.editor.buildView(10);
                break :blk &s.editor_view_buf;
            } else null,
            .boxdraw_opts = .{
                .enabled = bd.enabled,
                .box_drawing = bd.box_drawing,
                .block_elements = bd.block_elements,
                .powerline = bd.powerline,
            },
            .row_cache_enabled = s.cfg.modules.renderer.row_cache,
            .draw_bold_with_bright = s.cfg.draw_bold_with_bright,
            .cursor_thickness = s.cfg.cursor_thickness,
            .vi_cursor_shape = s.cfg.cursor_vi_shape orelse .block,
            .glyph_offset_x = s.cfg.font_glyph_offset_x,
            .glyph_offset_y = s.cfg.font_glyph_offset_y,
            .scrollbar = s.cfg.modules.scrollbar.enabled,
            .scrollbar_width = s.cfg.modules.scrollbar.width,
            .scrollbar_auto_hide = s.cfg.modules.scrollbar.auto_hide,
            .scrollbar_min_thumb_px = s.cfg.modules.scrollbar.min_thumb_px,
        };
    }
};

test "app state: scroll pinning, vi mode, search, prompt jumps, kitty, and paste" {
    const gpa = std.testing.allocator;
    var s = try State.init(gpa, .{ .cols = 20, .lines = 4, .history = 50 });
    defer s.deinit();

    // OSC 133 prompts + output
    s.feed("\x1b]133;A\x07$ first cmd\r\nhello world\r\n\x1b]133;A\x07$ second\r\nerr line\r\n\x1b]133;A\x07$ third");
    try std.testing.expectEqual(@as(usize, 1), s.term.main.history());

    // Scroll pinning keeps offset tracking new output
    s.scroll(1);
    try std.testing.expectEqual(@as(usize, 1), s.offset);
    s.feed("\r\nnew line");
    try std.testing.expectEqual(@as(usize, 2), s.offset);

    // Jump to previous prompt
    s.scrollPrompt(false);
    try std.testing.expect(s.offset > 0);

    // Search forward/backward
    var fx: Effects = .{};
    s.enterSearch(.backward);
    s.keyEvent(.char('H'), 'h', .{}, .press, &fx);
    s.keyEvent(.char('E'), 'e', .{}, .press, &fx);
    s.keyEvent(.char('L'), 'l', .{}, .press, &fx);
    try std.testing.expectEqual(@as(usize, 1), s.search.matches.items.len);
    s.keyEvent(.enter, null, .{}, .press, &fx);
    try std.testing.expect(!s.search.active);

    // Vi mode navigation + visual selection + yank
    s.toggleVi();
    try std.testing.expect(s.vi_mode);
    const fr = s.frame(0, 0);
    try std.testing.expect(fr.vi_cursor != null);
    // Shift+4 acts as '$' even on non-Latin layouts where it produces a different char
    s.vi_pos.x = 0;
    fx = .{};
    s.keyEvent(.char('4'), ';', .{ .shift = true }, .press, &fx);
    try std.testing.expectEqual(s.term.screen().cols - 1, s.vi_pos.x);
    try std.testing.expect(fr.status_bar != null);
    fx = .{};
    s.keyEvent(.char('V'), 'v', .{}, .press, &fx);
    s.keyEvent(.char('L'), 'l', .{}, .press, &fx);
    s.keyEvent(.char('Y'), 'y', .{}, .press, &fx);
    try std.testing.expect(fx.copy);
    try std.testing.expect(!s.vi_mode);

    // Kitty keyboard protocol active
    s.feed("\x1b[>1u");
    fx = .{};
    s.keyEvent(.escape, null, .{}, .press, &fx);
    try std.testing.expectEqualStrings("\x1b[27u", fx.writeSlice());

    // Disabling kitty_keyboard live stops encoding and queries immediately
    s.cfg.modules.kitty_keyboard.enabled = false;
    s.syncModules();
    fx = .{};
    s.keyEvent(.escape, null, .{}, .press, &fx);
    try std.testing.expectEqualStrings("\x1b", fx.writeSlice());
    s.feed("\x1b[?u");
    try std.testing.expectEqualStrings("", s.term.reply.items);

    // Re-enabling restores Kitty encoding
    s.cfg.modules.kitty_keyboard.enabled = true;
    s.syncModules();
    fx = .{};
    s.keyEvent(.escape, null, .{}, .press, &fx);
    try std.testing.expectEqualStrings("\x1b[27u", fx.writeSlice());

    // Paste strips ESC and normalizes LF -> CR
    var pasted: std.ArrayList(u8) = .empty;
    defer pasted.deinit(gpa);
    try State.formatPaste(gpa, "a\x1b[201~\r\nb\nc", true, &pasted);
    try std.testing.expectEqualStrings("\x1b[200~a[201~\rb\rc\x1b[201~", pasted.items);

    // OSC 52 clipboard read reply
    const o52 = try State.formatOsc52Reply(gpa, "OSC52_READ_ME");
    defer gpa.free(o52);
    try std.testing.expectEqualStrings("\x1b]52;c;T1NDNTJfUkVBRF9NRQ==\x07", o52);
    const o52_empty = try State.formatOsc52Reply(gpa, "");
    defer gpa.free(o52_empty);
    try std.testing.expectEqualStrings("\x1b]52;c;\x07", o52_empty);
}

test "app state: clickable wrapped URLs, hover, drag suppression, and URL hints" {
    const gpa = std.testing.allocator;
    var s = try State.init(gpa, .{ .cols = 20, .lines = 6, .history = 20 });
    defer s.deinit();

    const url = "https://example.com/auth/login?very_long_token=1234567890";
    s.feed(url);

    var fx: Effects = .{};
    // Hover over wrapped row 1 detects full URL
    s.mouseEvent(.motion, 3, 5, 1, 40, 20, 200, 100, 400, .{}, &fx);
    try std.testing.expect(s.hovered_url != null);
    try std.testing.expectEqualStrings(url, s.hovered_uri.items);
    try std.testing.expect(fx.redraw);

    // Unfocused click must NOT open URL
    s.focused = false;
    fx = .{};
    s.mouseEvent(.press, 0, 5, 1, 40, 20, 200, 1000, 400, .{}, &fx);
    s.mouseEvent(.release, 0, 5, 1, 40, 20, 200, 1050, 400, .{}, &fx);
    try std.testing.expectEqual(@as(?[]const u8, null), fx.openUrl());

    // Focused plain single click opens full wrapped URL
    s.focused = true;
    fx = .{};
    s.mouseEvent(.press, 0, 5, 1, 40, 20, 200, 2000, 400, .{}, &fx);
    s.mouseEvent(.release, 0, 5, 1, 40, 20, 200, 2050, 400, .{}, &fx);
    try std.testing.expectEqualStrings(url, fx.openUrl().?);

    // Drag across URL selects text and does NOT open URL
    fx = .{};
    s.mouseEvent(.press, 0, 2, 0, 16, 4, 200, 3000, 400, .{}, &fx);
    s.mouseEvent(.motion, 0, 8, 0, 64, 4, 200, 3020, 400, .{}, &fx);
    s.mouseEvent(.release, 0, 8, 0, 64, 4, 200, 3050, 400, .{}, &fx);
    try std.testing.expect(s.selection != null);
    try std.testing.expectEqual(@as(?[]const u8, null), fx.openUrl());

    // Ctrl+Click opens immediately even with existing selection
    fx = .{};
    s.mouseEvent(.press, 0, 2, 2, 16, 40, 200, 4000, 400, .{ .ctrl = true }, &fx);
    try std.testing.expectEqualStrings(url, fx.openUrl().?);

    // URL hints (Ctrl+Shift+O -> press 'a')
    fx = .{};
    s.keyEvent(.char('O'), 'O', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(s.hints_active);
    try std.testing.expectEqual(@as(usize, 1), s.render_hints.items.len);
    fx = .{};
    s.keyEvent(.char('A'), 'a', .{}, .press, &fx);
    try std.testing.expect(!s.hints_active);
    try std.testing.expectEqualStrings(url, fx.openUrl().?);
}

test "app state: quick select, command palette, unsafe paste guard, last output, theme toggle, primary selection" {
    const gpa = std.testing.allocator;
    var s = try State.init(gpa, .{ .cols = 60, .lines = 10, .history = 20 });
    defer s.deinit();

    // QuickSelect detects file path and copies on label press
    s.feed("\x1b]133;A\x07$ cat\r\n\x1b]133;C\x07src/main.zig:12\r\n\x1b]133;D;0\x07\x1b]133;A\x07$ ");
    var fx: Effects = .{};
    s.keyEvent(.char('U'), 'U', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(s.hints_active);
    try std.testing.expectEqual(HintsMode.quick_select, s.hints_mode);
    fx = .{};
    s.keyEvent(.char('A'), 'a', .{}, .press, &fx);
    try std.testing.expectEqualStrings("src/main.zig:12", fx.copyText().?);

    // Copy last output
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try std.testing.expect(try s.extractLastOutput(gpa, &out));
    try std.testing.expectEqualStrings("src/main.zig:12", out.items);

    // Command palette opens on Ctrl+Shift+P, filters, runs ToggleTheme
    s.feed("\x1b[?2031h");
    fx = .{};
    s.keyEvent(.char('P'), 'P', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(s.palette.active);
    for ("thm") |ch| s.keyEvent(.char(ch), ch, .{}, .press, &fx);
    fx = .{};
    s.keyEvent(.enter, null, .{}, .press, &fx);
    try std.testing.expect(!s.palette.active);
    try std.testing.expect(fx.toggle_theme);

    fx = .{};
    s.toggleTheme(&fx);
    try std.testing.expect(!s.term.is_dark);
    try std.testing.expectEqualStrings("\x1b[?997;2n", fx.writeSlice());

    // Unsafe paste guard
    try std.testing.expect(s.submitPaste("single line"));
    try std.testing.expect(!s.submitPaste("echo a\necho b"));
    try std.testing.expect(s.pending_paste_active);
    fx = .{};
    s.keyEvent(.char('S'), 's', .{}, .press, &fx);
    try std.testing.expect(fx.confirm_paste_flat);
    out.clearRetainingCapacity();
    try s.takePendingPaste(gpa, true, &out);
    try std.testing.expectEqualStrings("echo a echo b", out.items);
    // Allowed directly when bracketed paste is on
    s.feed("\x1b[?2004h");
    try std.testing.expect(s.submitPaste("line1\nline2"));

    // Middle-click requests primary paste
    fx = .{};
    s.mouseEvent(.press, 1, 0, 0, 0, 0, 200, 100, 400, .{}, &fx);
    try std.testing.expect(fx.primary_paste);
}

test "app state: search follows [modules.search] settings" {
    const gpa = std.testing.allocator;
    var s = try State.init(gpa, .{ .cols = 40, .lines = 6, .history = 20 });
    defer s.deinit();
    s.feed("Привіт світ");

    const typed = struct {
        fn f(st: *State, q: []const u8) !usize {
            st.enterSearch(.backward);
            var it = (try std.unicode.Utf8View.init(q)).iterator();
            while (it.nextCodepoint()) |cp| st.appendSearchChar(cp, 0);
            return st.search.matches.items.len;
        }
    }.f;
    try std.testing.expectEqual(1, try typed(&s, "привіт"));
    try std.testing.expectEqual(1, try typed(&s, "св.т"));
    // Applies to the next keystroke, so a live config reload works too.
    s.cfg.modules.search.smart_case = false;
    try std.testing.expectEqual(0, try typed(&s, "привіт"));
    s.cfg.modules.search.regex = false;
    try std.testing.expectEqual(0, try typed(&s, "св.т"));
}

test "app state: disabled modules suppress all corresponding features" {
    const gpa = std.testing.allocator;
    var cfg: Config = .{ .cols = 40, .lines = 6, .history = 20 };
    cfg.modules = config.modules.Modules.minimal();
    var s = try State.init(gpa, cfg);
    defer s.deinit();

    s.feed("https://example.com\r\n\x1b]9;4;1;80\x07\x1b[>1u");
    try std.testing.expectEqual(core.terminal.ProgressState.hidden, s.term.progress.state);
    try std.testing.expectEqual(@as(u8, 0), s.term.keyboardFlags());

    var fx: Effects = .{};
    s.mouseEvent(.motion, 3, 2, 0, 16, 4, 200, 100, 400, .{}, &fx);
    try std.testing.expect(s.hovered_url == null);

    s.mouseEvent(.press, 0, 2, 0, 16, 4, 200, 200, 400, .{ .ctrl = true }, &fx);
    try std.testing.expectEqual(@as(?[]const u8, null), fx.openUrl());

    s.keyEvent(.char(' '), ' ', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(!s.vi_mode);

    s.keyEvent(.char('P'), 'P', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(!s.palette.active);

    s.keyEvent(.char('O'), 'O', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(!s.hints_active);

    try std.testing.expect(s.submitPaste("a\nb"));

    fx = .{};
    s.mouseEvent(.press, 1, 0, 0, 0, 0, 200, 300, 400, .{}, &fx);
    try std.testing.expect(!fx.primary_paste);
}

test "dynamic padding and mouse hit-testing at 100% and 125% scale" {
    const eq = std.testing.expectEqual;

    // 1. Disabled dynamic_padding returns clamped base padding.
    try eq([2]i32{ 4, 6 }, contentPadding(800, 600, 80, 24, 9, 18, 4, 6, false));
    try eq([2]i32{ 0, 0 }, contentPadding(800, 600, 80, 24, 9, 18, -5, -1, false));

    // 2. Enabled dynamic_padding centers leftover pixels symmetrically (100% scale).
    // Grid: 10*10 = 100 x 5*20 = 100 inside 115 x 109 -> spare 15, 9 -> eff pad 7, 4.
    const pad_100 = contentPadding(115, 109, 10, 5, 10, 20, 0, 0, true);
    try eq([2]i32{ 7, 4 }, pad_100);
    // Respects base padding floor when spare space is smaller.
    try eq([2]i32{ 10, 8 }, contentPadding(115, 109, 10, 5, 10, 20, 10, 8, true));

    // Mouse mapping at 100% (scale_120 = 120) including left/top/right/bottom margins.
    try eq([2]usize{ 0, 0 }, cellAtPixel(fixedToPhys(0, 120), fixedToPhys(0, 120), 0, 0, pad_100[0], pad_100[1], 10, 20, 10, 5));
    try eq([2]usize{ 0, 0 }, cellAtPixel(fixedToPhys(7 * 256, 120), fixedToPhys(4 * 256, 120), 0, 0, pad_100[0], pad_100[1], 10, 20, 10, 5));
    try eq([2]usize{ 1, 0 }, cellAtPixel(fixedToPhys(17 * 256, 120), fixedToPhys(4 * 256, 120), 0, 0, pad_100[0], pad_100[1], 10, 20, 10, 5));
    try eq([2]usize{ 9, 4 }, cellAtPixel(fixedToPhys(114 * 256, 120), fixedToPhys(108 * 256, 120), 0, 0, pad_100[0], pad_100[1], 10, 20, 10, 5));

    // 3. 125% fractional scale (scale_120 = 150) with sub-pixel logical coordinates.
    // Suppose pane is at physical (200, 30), size 123 x 114, cell 10 x 20, 10x5 grid -> eff pad (11, 7).
    const pad_125 = contentPadding(123, 114, 10, 5, 10, 20, 0, 0, true);
    try eq([2]i32{ 11, 7 }, pad_125);
    // Physical x = 200 + 11 + 10 = 221 starts col 1 -> logical x = 221 / 1.25 = 176.8.
    // Physical x = 220 ends col 0 -> logical 176.79 (~176.79 * 256 = 45258).
    const fx_col0: i32 = 45258;
    const fx_col1: i32 = @intFromFloat(@round(176.8 * 256.0));
    try eq(@as(i32, 220), fixedToPhys(fx_col0, 150));
    try eq(@as(i32, 221), fixedToPhys(fx_col1, 150));
    try eq([2]usize{ 0, 0 }, cellAtPixel(fixedToPhys(fx_col0, 150), fixedToPhys(37 * 256 / 125 * 100, 150), 200, 30, pad_125[0], pad_125[1], 10, 20, 10, 5));
    try eq([2]usize{ 1, 0 }, cellAtPixel(fixedToPhys(fx_col1, 150), fixedToPhys(37 * 256 / 125 * 100, 150), 200, 30, pad_125[0], pad_125[1], 10, 20, 10, 5));
    // Sub-pixel logical pair 13.59 vs 13.60 at 125% -> physical 16 vs 17.
    const fx_1359: i32 = @intFromFloat(@round(13.59 * 256.0));
    const fx_1360: i32 = @intFromFloat(@round(13.60 * 256.0));
    try eq(@as(i32, 16), fixedToPhys(fx_1359, 150));
    try eq(@as(i32, 17), fixedToPhys(fx_1360, 150));
    try eq([2]usize{ 0, 0 }, cellAtPixel(fixedToPhys(fx_1359, 150), 10, 0, 0, 7, 4, 10, 20, 10, 5));
    try eq([2]usize{ 1, 0 }, cellAtPixel(fixedToPhys(fx_1360, 150), 10, 0, 0, 7, 4, 10, 20, 10, 5));
}

test "rename tab modal and pane resize / tab pin / reorder actions" {
    const gpa = std.testing.allocator;
    var s = try State.init(gpa, .{ .cols = 40, .lines = 10, .history = 20 });
    defer s.deinit();

    // Open rename tab modal, type UTF-8, backspace, commit
    var fx: Effects = .{};
    s.keyEvent(.char('A'), 'A', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(fx.rename_tab_open);
    s.openRenameTab("Old");
    try std.testing.expect(s.frame(0, 0).overlay != null);
    s.keyEvent(.backspace, null, .{}, .press, &fx);
    s.keyEvent(.char('ї'), 'ї', .{}, .press, &fx);
    fx = .{};
    s.keyEvent(.enter, null, .{}, .press, &fx);
    try std.testing.expect(!s.rename_tab_active);
    try std.testing.expect(fx.rename_tab_commit);
    try std.testing.expectEqualStrings("Olї", fx.renameTabText());

    // Escape cancels without committing
    s.openRenameTab("Keep");
    fx = .{};
    s.keyEvent(.escape, null, .{}, .press, &fx);
    try std.testing.expect(!s.rename_tab_active);
    try std.testing.expect(!fx.rename_tab_commit);

    // Resize / pin / move actions
    fx = .{};
    s.keyEvent(.left, null, .{ .ctrl = true, .alt = true, .shift = true }, .press, &fx);
    try std.testing.expectEqual(@as(?mux.FocusDir, .left), fx.resize_pane);
    fx = .{};
    s.keyEvent(.char('I'), 'I', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(fx.toggle_pin_tab);
    fx = .{};
    s.keyEvent(.page_up, null, .{ .alt = true, .shift = true }, .press, &fx);
    try std.testing.expectEqual(@as(i8, -1), fx.move_tab_delta);
    fx = .{};
    s.keyEvent(.page_down, null, .{ .alt = true, .shift = true }, .press, &fx);
    try std.testing.expectEqual(@as(i8, 1), fx.move_tab_delta);
}

test "theme picker live preview/apply/revert and profile picker Enter/Shift+Enter" {
    const gpa = std.testing.allocator;
    var s = try State.init(gpa, .{ .cols = 40, .lines = 10, .history = 20 });
    defer s.deinit();

    // Shortcuts open pickers
    var fx: Effects = .{};
    s.keyEvent(.char('K'), 'K', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(fx.choose_theme_open);
    fx = .{};
    s.keyEvent(.char('N'), 'N', .{ .ctrl = true, .shift = true }, .press, &fx);
    try std.testing.expect(fx.profile_picker_open);
    try std.testing.expect(!fx.profile_picker_window);

    // Theme picker previews on Down, applies on Enter, reverts on Esc
    s.picker.begin(gpa, .theme);
    s.picker.addEntry(gpa, "zterm-dark", "zterm-dark", "dark");
    s.picker.addEntry(gpa, "foot", "foot", "dark");
    s.picker.finishOpen(gpa, "zterm-dark");
    try std.testing.expect(s.frame(0, 0).overlay != null);
    fx = .{};
    s.keyEvent(.down, null, .{}, .press, &fx);
    try std.testing.expectEqualStrings("foot", fx.themePreview().?);
    fx = .{};
    s.keyEvent(.enter, null, .{}, .press, &fx);
    try std.testing.expectEqualStrings("foot", fx.themeApply().?);
    try std.testing.expect(!s.picker.isActive());

    s.picker.begin(gpa, .theme);
    s.picker.addEntry(gpa, "nord", "nord", "dark");
    s.picker.finishOpen(gpa, null);
    fx = .{};
    s.keyEvent(.escape, null, .{}, .press, &fx);
    try std.testing.expect(fx.theme_revert);
    try std.testing.expect(!s.picker.isActive());

    // Profile tab picker: Enter -> tab, Shift+Enter -> window
    s.picker.begin(gpa, .profile_tab);
    s.picker.addEntry(gpa, "dev", "dev", "Dev");
    s.picker.finishOpen(gpa, null);
    fx = .{};
    s.keyEvent(.enter, null, .{}, .press, &fx);
    try std.testing.expectEqualStrings("dev", fx.profileLaunch().?);
    try std.testing.expect(!fx.profile_launch_window);

    s.picker.begin(gpa, .profile_tab);
    s.picker.addEntry(gpa, "ssh", "ssh", "SSH");
    s.picker.finishOpen(gpa, null);
    fx = .{};
    s.keyEvent(.enter, null, .{ .shift = true }, .press, &fx);
    try std.testing.expectEqualStrings("ssh", fx.profileLaunch().?);
    try std.testing.expect(fx.profile_launch_window);
}

fn hexVal(b: u8) ?u8 {
    return switch (b) {
        '0'...'9' => b - '0',
        'a'...'f' => b - 'a' + 10,
        'A'...'F' => b - 'A' + 10,
        else => null,
    };
}

fn needsShellQuote(s: []const u8) bool {
    if (s.len == 0) return true;
    for (s) |b| {
        if (b <= ' ' or b == 0x7f) return true;
        switch (b) {
            '\'', '"', '\\', '`', '$', '&', '|', ';', '(', ')', '<', '>', '*', '?', '[', ']', '{', '}', '~', '#', '!' => return true,
            else => {},
        }
    }
    return false;
}

/// Parses a `text/uri-list` drag-and-drop payload into space-separated POSIX shell-safe paths/URIs.
pub fn formatDroppedUriList(gpa: std.mem.Allocator, raw: []const u8, out: *std.ArrayList(u8)) !void {
    var item: std.ArrayList(u8) = .empty;
    defer item.deinit(gpa);
    var count: usize = 0;

    var it = std.mem.splitAny(u8, raw, "\r\n");
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;

        item.clearRetainingCapacity();
        if (std.mem.startsWith(u8, line, "file://")) {
            const after = line["file://".len..];
            const path_enc = if (std.mem.findScalar(u8, after, '/')) |slash| after[slash..] else after;
            var i: usize = 0;
            while (i < path_enc.len) : (i += 1) {
                if (path_enc[i] == '%' and i + 2 < path_enc.len) {
                    if (hexVal(path_enc[i + 1])) |hi| {
                        if (hexVal(path_enc[i + 2])) |lo| {
                            try item.append(gpa, (hi << 4) | lo);
                            i += 2;
                            continue;
                        }
                    }
                }
                try item.append(gpa, path_enc[i]);
            }
        } else {
            try item.appendSlice(gpa, line);
        }

        if (count > 0) try out.append(gpa, ' ');
        count += 1;
        if (needsShellQuote(item.items)) {
            try out.append(gpa, '\'');
            for (item.items) |b| {
                if (b == '\'') {
                    try out.appendSlice(gpa, "'\\''");
                } else {
                    try out.append(gpa, b);
                }
            }
            try out.append(gpa, '\'');
        } else {
            try out.appendSlice(gpa, item.items);
        }
    }
}

test "formatDroppedUriList parses file URIs, comments, quotes, and URLs" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    try formatDroppedUriList(gpa, "file:///tmp/hello%20world.txt\r\n", &out);
    try std.testing.expectEqualStrings("'/tmp/hello world.txt'", out.items);

    out.clearRetainingCapacity();
    try formatDroppedUriList(
        gpa,
        "# comment\r\nfile://localhost/home/user/it's%20ok.zig\r\n\r\nfile:///tmp/plain.txt\nhttps://example.com/a?b=1\r\n",
        &out,
    );
    try std.testing.expectEqualStrings(
        "'/home/user/it'\\''s ok.zig' /tmp/plain.txt 'https://example.com/a?b=1'",
        out.items,
    );
}

test {
    _ = @import("config_editor.zig");
    _ = @import("mux.zig");
    _ = @import("palette_ui.zig");
    _ = @import("session.zig");
}
