//! Command Palette overlay (Ctrl+Shift+P) with fuzzy matching.
const std = @import("std");
const input = @import("input");
const render = @import("render");

pub const Entry = struct {
    label: []const u8,
    shortcut: []const u8,
    action: input.Action,
};

pub const entries = [_]Entry{
    .{ .label = "QuickSelect (URLs, paths, SHAs, IPs, UUIDs)", .shortcut = "Ctrl+Shift+U", .action = .quick_select },
    .{ .label = "URL Hints (Open link)", .shortcut = "Ctrl+Shift+O", .action = .show_urls },
    .{ .label = "Search Forward", .shortcut = "Ctrl+Shift+F", .action = .search_forward },
    .{ .label = "Search Backward", .shortcut = "Ctrl+Shift+B", .action = .search_backward },
    .{ .label = "Toggle Vi Mode", .shortcut = "Ctrl+Shift+Space", .action = .toggle_vi_mode },
    .{ .label = "Copy Last Command Output", .shortcut = "Ctrl+Shift+Y", .action = .copy_last_output },
    .{ .label = "Open Last Output in Pager/Editor", .shortcut = "Ctrl+Shift+G", .action = .pipe_last_output },
    .{ .label = "Open Scrollback in Pager/Editor", .shortcut = "Ctrl+Shift+E", .action = .pipe_scrollback },
    .{ .label = "New Tab", .shortcut = "Ctrl+Shift+T", .action = .new_tab },
    .{ .label = "Next Tab", .shortcut = "Ctrl+Tab", .action = .next_tab },
    .{ .label = "Previous Tab", .shortcut = "Ctrl+Shift+Tab", .action = .prev_tab },
    .{ .label = "Split Horizontal", .shortcut = "Ctrl+Shift+D", .action = .split_horizontal },
    .{ .label = "Split Vertical", .shortcut = "Ctrl+Shift+R", .action = .split_vertical },
    .{ .label = "Toggle Pane Zoom", .shortcut = "Ctrl+Shift+M", .action = .toggle_pane_zoom },
    .{ .label = "Close Pane / Tab", .shortcut = "Ctrl+Shift+W", .action = .close_pane },
    .{ .label = "Focus Pane Left", .shortcut = "Alt+Shift+Left", .action = .focus_pane_left },
    .{ .label = "Focus Pane Right", .shortcut = "Alt+Shift+Right", .action = .focus_pane_right },
    .{ .label = "Focus Pane Up", .shortcut = "Alt+Shift+Up", .action = .focus_pane_up },
    .{ .label = "Focus Pane Down", .shortcut = "Alt+Shift+Down", .action = .focus_pane_down },
    .{ .label = "Resize Pane Left", .shortcut = "Ctrl+Alt+Shift+Left", .action = .resize_pane_left },
    .{ .label = "Resize Pane Right", .shortcut = "Ctrl+Alt+Shift+Right", .action = .resize_pane_right },
    .{ .label = "Resize Pane Up", .shortcut = "Ctrl+Alt+Shift+Up", .action = .resize_pane_up },
    .{ .label = "Resize Pane Down", .shortcut = "Ctrl+Alt+Shift+Down", .action = .resize_pane_down },
    .{ .label = "Rename Tab", .shortcut = "Ctrl+Shift+A", .action = .rename_tab },
    .{ .label = "Toggle Pin Tab", .shortcut = "Ctrl+Shift+I", .action = .toggle_pin_tab },
    .{ .label = "Move Tab Left", .shortcut = "Alt+Shift+PageUp", .action = .move_tab_left },
    .{ .label = "Move Tab Right", .shortcut = "Alt+Shift+PageDown", .action = .move_tab_right },
    .{ .label = "Jump to Previous Prompt", .shortcut = "Ctrl+Shift+Z", .action = .scroll_prev_prompt },
    .{ .label = "Jump to Next Prompt", .shortcut = "Ctrl+Shift+X", .action = .scroll_next_prompt },
    .{ .label = "Toggle Dark / Light Theme", .shortcut = "Ctrl+Shift+L", .action = .toggle_theme },
    .{ .label = "Increase Opacity", .shortcut = "Ctrl+Shift+PageUp", .action = .opacity_up },
    .{ .label = "Decrease Opacity", .shortcut = "Ctrl+Shift+PageDown", .action = .opacity_down },
    .{ .label = "Reset Opacity", .shortcut = "", .action = .opacity_reset },
    .{ .label = "Increase Font Size", .shortcut = "Ctrl+=", .action = .font_bigger },
    .{ .label = "Decrease Font Size", .shortcut = "Ctrl+-", .action = .font_smaller },
    .{ .label = "Reset Font Size", .shortcut = "Ctrl+0", .action = .font_reset },
    .{ .label = "Toggle Fullscreen", .shortcut = "Alt+Enter", .action = .fullscreen },
    .{ .label = "Clear Scrollback History", .shortcut = "", .action = .clear_history },
    .{ .label = "Reload Configuration", .shortcut = "", .action = .reload_config },
    .{ .label = "Save Session", .shortcut = "", .action = .save_session },
    .{ .label = "Restore Session", .shortcut = "", .action = .restore_session },
    .{ .label = "Detach Session", .shortcut = "Ctrl+Shift+Q", .action = .detach_session },
    .{ .label = "New Window", .shortcut = "", .action = .new_window },
    .{ .label = "Quit", .shortcut = "", .action = .quit },
};

/// Case-insensitive subsequence fuzzy score; null if `query` does not match `hay`.
pub fn fuzzyScore(hay: []const u8, query: []const u8) ?i32 {
    if (query.len == 0) return 0;
    var score: i32 = 0;
    var qi: usize = 0;
    var prev_match: ?usize = null;
    for (hay, 0..) |hc, hi| {
        if (qi >= query.len) break;
        if (std.ascii.toLower(hc) != std.ascii.toLower(query[qi])) continue;
        score += 10;
        if (hi == 0 or hay[hi - 1] == ' ' or hay[hi - 1] == '/' or hay[hi - 1] == '-') {
            score += 15;
        }
        if (prev_match) |pm| {
            if (hi == pm + 1) score += 20;
        }
        prev_match = hi;
        qi += 1;
    }
    if (qi < query.len) return null;
    return score - @as(i32, @intCast(hay.len / 4));
}

pub const Palette = struct {
    active: bool = false,
    query: std.ArrayList(u8) = .empty,
    matches: std.ArrayList(usize) = .empty,
    selected: usize = 0,
    gen: u64 = 0,

    pub fn deinit(p: *Palette, gpa: std.mem.Allocator) void {
        p.query.deinit(gpa);
        p.matches.deinit(gpa);
    }

    pub fn open(p: *Palette, gpa: std.mem.Allocator) void {
        p.active = true;
        p.query.clearRetainingCapacity();
        p.selected = 0;
        p.refresh(gpa);
        p.gen +%= 1;
    }

    pub fn close(p: *Palette) void {
        if (!p.active) return;
        p.active = false;
        p.gen +%= 1;
    }

    pub fn pushChar(p: *Palette, gpa: std.mem.Allocator, cp: u21) void {
        if (cp < 0x20 or cp == 0x7f) return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        p.query.appendSlice(gpa, buf[0..n]) catch return;
        p.selected = 0;
        p.refresh(gpa);
        p.gen +%= 1;
    }

    pub fn popChar(p: *Palette, gpa: std.mem.Allocator) void {
        if (p.query.items.len == 0) return;
        var i = p.query.items.len - 1;
        while (i > 0 and (p.query.items[i] & 0xc0) == 0x80) i -= 1;
        p.query.items.len = i;
        p.selected = 0;
        p.refresh(gpa);
        p.gen +%= 1;
    }

    pub fn move(p: *Palette, delta: i32) void {
        if (p.matches.items.len == 0) return;
        const n: i32 = @intCast(p.matches.items.len);
        const cur: i32 = @intCast(p.selected);
        p.selected = @intCast(@mod(cur + delta, n));
        p.gen +%= 1;
    }

    pub fn selectedAction(p: *const Palette) ?input.Action {
        if (p.matches.items.len == 0 or p.selected >= p.matches.items.len) return null;
        return entries[p.matches.items[p.selected]].action;
    }

    fn refresh(p: *Palette, gpa: std.mem.Allocator) void {
        p.matches.clearRetainingCapacity();
        const Scored = struct { idx: usize, score: i32 };
        var scored: std.ArrayList(Scored) = .empty;
        defer scored.deinit(gpa);
        for (entries, 0..) |e, i| {
            if (fuzzyScore(e.label, p.query.items)) |sc| {
                scored.append(gpa, .{ .idx = i, .score = sc }) catch return;
            }
        }
        std.mem.sort(Scored, scored.items, {}, struct {
            fn lt(_: void, a: Scored, b: Scored) bool {
                if (a.score != b.score) return a.score > b.score;
                return a.idx < b.idx;
            }
        }.lt);
        for (scored.items) |s| p.matches.append(gpa, s.idx) catch return;
    }

    pub fn fillItems(p: *const Palette, items_buf: []render.OverlayItem) []const render.OverlayItem {
        const max_vis = @min(items_buf.len, 10);
        if (p.matches.items.len == 0) return items_buf[0..0];
        const start = if (p.selected >= max_vis) p.selected - max_vis + 1 else 0;
        const end = @min(p.matches.items.len, start + max_vis);
        var n: usize = 0;
        for (start..end) |mi| {
            const e = entries[p.matches.items[mi]];
            items_buf[n] = .{
                .label = e.label,
                .shortcut = e.shortcut,
                .selected = mi == p.selected,
            };
            n += 1;
        }
        return items_buf[0..n];
    }
};

test "command palette fuzzy search, navigation, and selection" {
    const gpa = std.testing.allocator;
    var p: Palette = .{};
    defer p.deinit(gpa);

    p.open(gpa);
    try std.testing.expectEqual(entries.len, p.matches.items.len);

    for ("thm") |ch| p.pushChar(gpa, ch);
    try std.testing.expect(p.matches.items.len >= 1);
    try std.testing.expectEqual(input.Action.toggle_theme, p.selectedAction().?);

    p.popChar(gpa);
    p.popChar(gpa);
    p.popChar(gpa);
    try std.testing.expectEqual(entries.len, p.matches.items.len);

    p.move(-1);
    try std.testing.expectEqual(entries.len - 1, p.selected);
    try std.testing.expectEqual(input.Action.quit, p.selectedAction().?);
}
