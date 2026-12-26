//! Platform-independent application state: scrollback, selection, Vi mode,
//! history search, prompt navigation, bindings, mouse and clipboard helpers.
const std = @import("std");
const core = @import("core");
const input = @import("input");
const config = @import("config");
const render = @import("render");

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
    paste: bool = false,
    font_size: ?f32 = null,
    fullscreen: bool = false,
    maximize: bool = false,
    minimize: bool = false,
    new_window: bool = false,
    quit: bool = false,
    open_url: ?[]const u8 = null,
    command: ?[]const []const u8 = null,
    chars: ?[]const u8 = null,
    /// True if the input should be forwarded to the OS text-input path (e.g. IME / char event).
    unhandled: bool = false,

    pub fn writeSlice(e: *Effects) []const u8 {
        return e.write_buf[0..e.write_len];
    }

    pub fn appendWrite(e: *Effects, bytes: []const u8) void {
        if (bytes.len > e.write_buf.len - e.write_len) return;
        @memcpy(e.write_buf[e.write_len..][0..bytes.len], bytes);
        e.write_len += bytes.len;
    }
};

pub const MouseEventKind = enum { press, release, motion };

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
    status_buf: [256]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, cfg: Config) !State {
        return .{
            .gpa = gpa,
            .cfg = cfg,
            .font_size = cfg.font_size,
            .term = try Terminal.init(gpa, cfg.cols, cfg.lines, cfg.history),
            .parser = .{ .gpa = gpa },
        };
    }

    pub fn deinit(s: *State) void {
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
        s.offset = @min(s.offset, s.term.screen().history());
        return true;
    }

    pub fn resetToBottom(s: *State) void {
        s.cursor_on = true;
        s.offset = 0;
        s.selection = null;
    }

    pub fn scroll(s: *State, delta: i64) void {
        const h: i64 = @intCast(s.term.screen().history());
        s.offset = @intCast(std.math.clamp(@as(i64, @intCast(s.offset)) + delta, 0, h));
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
            .scroll_prev_prompt => {
                s.scrollPrompt(false);
                out.redraw = true;
            },
            .scroll_next_prompt => {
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
            .toggle_vi_mode => {
                s.toggleVi();
                out.redraw = true;
            },
            .search_forward => {
                s.enterSearch(.forward);
                out.redraw = true;
            },
            .search_backward => {
                s.enterSearch(.backward);
                out.redraw = true;
            },
            .font_bigger => out.font_size = s.font_size + 1,
            .font_smaller => out.font_size = s.font_size - 1,
            .font_reset => out.font_size = s.cfg.font_size,
            .fullscreen => out.fullscreen = true,
            .maximize => out.maximize = true,
            .minimize => out.minimize = true,
            .new_window => out.new_window = true,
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
                s.search.update(s.gpa, g, focus_row);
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

    fn appendSearchChar(s: *State, cp: u21, focus_row: u64) void {
        if (cp < 0x20 or cp == 0x7f) return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        for (buf[0..n]) |b| s.search.pushByte(s.gpa, b) catch return;
        s.search.update(s.gpa, s.term.screen(), focus_row);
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

        const kitty_flags = s.term.keyboardFlags();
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
                if (button == 0) s.selectStart(px, py, at, now_ms, dbl_ms, mods, out);
            },
            .release => {
                if (s.held) |b| {
                    s.held = null;
                    _ = s.reportMouse(b, at, .release, mods, out);
                    return;
                }
                if (!s.selecting) return;
                s.selecting = false;
                if (s.selection != null and s.cfg.copy_on_select) out.copy = true;
            },
            .motion => {
                if (!s.selecting) {
                    _ = s.reportMouse(s.held orelse 3, at, .motion, mods, out);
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
        s.selecting = true;
        out.redraw = true;
        const p = s.pointAt(at[0], at[1]);
        if (mods.ctrl and s.clicks == 1) {
            const g = s.term.screen();
            const cell = g.abs(@intCast(p.row - g.evicted)).cellAt(p.x);
            if (s.term.linkUri(s.term.extras.get(cell.extra).link)) |uri| out.open_url = uri;
        }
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

    pub fn frame(s: *State, pad_x: i32, pad_y: i32) render.Frame {
        const style = s.term.cursor_style orelse s.cfg.cursor;
        var status: ?[]const u8 = null;
        if (s.search.active) {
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
            .status_bar = status,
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

    // Paste strips ESC and normalizes LF -> CR
    var pasted: std.ArrayList(u8) = .empty;
    defer pasted.deinit(gpa);
    try State.formatPaste(gpa, "a\x1b[201~\r\nb\nc", true, &pasted);
    try std.testing.expectEqualStrings("\x1b[200~a[201~\rb\rc\x1b[201~", pasted.items);
}
