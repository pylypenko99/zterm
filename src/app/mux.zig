//! Platform-independent tab and binary-split pane layout manager.
const std = @import("std");

pub const PaneId = u32;
pub const SplitDir = enum { horizontal, vertical };
pub const FocusDir = enum { left, right, up, down };

pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn contains(r: Rect, px: i32, py: i32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }
};

pub const PaneRect = struct {
    id: PaneId,
    rect: Rect,
    focused: bool,
};

pub const HitResult = union(enum) {
    none,
    tab: usize,
    pane: PaneId,
};

pub const DividerHit = struct {
    node: *Node,
    dir: SplitDir,
    container: Rect,
};

pub const Node = union(enum) {
    leaf: PaneId,
    split: struct {
        dir: SplitDir,
        ratio: f32 = 0.5,
        a: *Node,
        b: *Node,
    },

    pub fn destroy(n: *Node, gpa: std.mem.Allocator) void {
        switch (n.*) {
            .leaf => {},
            .split => |s| {
                s.a.destroy(gpa);
                s.b.destroy(gpa);
            },
        }
        gpa.destroy(n);
    }

    fn contains(n: *const Node, id: PaneId) bool {
        return switch (n.*) {
            .leaf => |pid| pid == id,
            .split => |s| s.a.contains(id) or s.b.contains(id),
        };
    }

    fn firstLeaf(n: *const Node) PaneId {
        return switch (n.*) {
            .leaf => |pid| pid,
            .split => |s| s.a.firstLeaf(),
        };
    }

    fn splitLeaf(n: *Node, gpa: std.mem.Allocator, target: PaneId, dir: SplitDir, new_id: PaneId) !bool {
        switch (n.*) {
            .leaf => |pid| {
                if (pid != target) return false;
                const a = try gpa.create(Node);
                errdefer gpa.destroy(a);
                const b = try gpa.create(Node);
                a.* = .{ .leaf = pid };
                b.* = .{ .leaf = new_id };
                n.* = .{ .split = .{ .dir = dir, .ratio = 0.5, .a = a, .b = b } };
                return true;
            },
            .split => |s| {
                if (try s.a.splitLeaf(gpa, target, dir, new_id)) return true;
                return try s.b.splitLeaf(gpa, target, dir, new_id);
            },
        }
    }

    /// Removes `target` leaf. Returns replacement child if `n` itself becomes empty/replaced.
    fn removeLeaf(n: *Node, gpa: std.mem.Allocator, target: PaneId) ?*Node {
        switch (n.*) {
            .leaf => return null,
            .split => |*s| {
                if (s.a.* == .leaf and s.a.leaf == target) {
                    const keep = s.b;
                    gpa.destroy(s.a);
                    return keep;
                }
                if (s.b.* == .leaf and s.b.leaf == target) {
                    const keep = s.a;
                    gpa.destroy(s.b);
                    return keep;
                }
                if (s.a.removeLeaf(gpa, target)) |rep| {
                    const old = s.a;
                    s.a = rep;
                    gpa.destroy(old);
                    return null;
                }
                if (s.b.removeLeaf(gpa, target)) |rep| {
                    const old = s.b;
                    s.b = rep;
                    gpa.destroy(old);
                    return null;
                }
                return null;
            },
        }
    }

    fn findNearestAncestorSplit(n: *Node, target: PaneId, want_dir: SplitDir) ?*Node {
        switch (n.*) {
            .leaf => return null,
            .split => |s| {
                const branch = if (s.a.contains(target)) s.a else if (s.b.contains(target)) s.b else return null;
                if (branch.findNearestAncestorSplit(target, want_dir)) |deeper| return deeper;
                return if (s.dir == want_dir) n else null;
            },
        }
    }

    fn hitTestDivider(n: *Node, px: i32, py: i32, rect: Rect, gap: i32, half_grab: i32) ?DividerHit {
        switch (n.*) {
            .leaf => return null,
            .split => |s| {
                if (s.dir == .horizontal) {
                    const avail = @max(0, rect.w - gap);
                    const aw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(avail)) * s.ratio));
                    const bw = @max(0, avail - aw);
                    const gx0 = rect.x + aw - half_grab;
                    const gx1 = rect.x + aw + gap + half_grab;
                    if (px >= gx0 and px < gx1 and py >= rect.y and py < rect.y + rect.h) {
                        return .{ .node = n, .dir = s.dir, .container = rect };
                    }
                    if (s.a.hitTestDivider(px, py, .{ .x = rect.x, .y = rect.y, .w = aw, .h = rect.h }, gap, half_grab)) |hit| return hit;
                    return s.b.hitTestDivider(px, py, .{ .x = rect.x + aw + gap, .y = rect.y, .w = bw, .h = rect.h }, gap, half_grab);
                } else {
                    const avail = @max(0, rect.h - gap);
                    const ah: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(avail)) * s.ratio));
                    const bh = @max(0, avail - ah);
                    const gy0 = rect.y + ah - half_grab;
                    const gy1 = rect.y + ah + gap + half_grab;
                    if (py >= gy0 and py < gy1 and px >= rect.x and px < rect.x + rect.w) {
                        return .{ .node = n, .dir = s.dir, .container = rect };
                    }
                    if (s.a.hitTestDivider(px, py, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = ah }, gap, half_grab)) |hit| return hit;
                    return s.b.hitTestDivider(px, py, .{ .x = rect.x, .y = rect.y + ah + gap, .w = rect.w, .h = bh }, gap, half_grab);
                }
            },
        }
    }

    fn collectLayout(n: *const Node, gpa: std.mem.Allocator, rect: Rect, gap: i32, active: PaneId, out: *std.ArrayList(PaneRect)) !void {
        switch (n.*) {
            .leaf => |pid| try out.append(gpa, .{ .id = pid, .rect = rect, .focused = pid == active }),
            .split => |s| {
                if (s.dir == .horizontal) {
                    const avail = @max(0, rect.w - gap);
                    const aw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(avail)) * s.ratio));
                    const bw = @max(0, avail - aw);
                    try s.a.collectLayout(gpa, .{ .x = rect.x, .y = rect.y, .w = aw, .h = rect.h }, gap, active, out);
                    try s.b.collectLayout(gpa, .{ .x = rect.x + aw + gap, .y = rect.y, .w = bw, .h = rect.h }, gap, active, out);
                } else {
                    const avail = @max(0, rect.h - gap);
                    const ah: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(avail)) * s.ratio));
                    const bh = @max(0, avail - ah);
                    try s.a.collectLayout(gpa, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = ah }, gap, active, out);
                    try s.b.collectLayout(gpa, .{ .x = rect.x, .y = rect.y + ah + gap, .w = rect.w, .h = bh }, gap, active, out);
                }
            },
        }
    }
};

pub const Tab = struct {
    root: *Node,
    active_pane: PaneId,
    zoomed: bool = false,
    pinned: bool = false,
    title: ?[]u8 = null,

    pub fn deinit(t: *Tab, gpa: std.mem.Allocator) void {
        if (t.title) |s| gpa.free(s);
        t.root.destroy(gpa);
    }
};

pub const Workspace = struct {
    gpa: std.mem.Allocator,
    tabs: std.ArrayList(Tab) = .empty,
    active_tab: usize = 0,
    show_single_tab_bar: bool = false,

    pub fn init(gpa: std.mem.Allocator, initial_pane: PaneId) !Workspace {
        var ws: Workspace = .{ .gpa = gpa };
        errdefer ws.deinit();
        try ws.newTab(initial_pane);
        return ws;
    }

    pub fn deinit(ws: *Workspace) void {
        for (ws.tabs.items) |*t| t.deinit(ws.gpa);
        ws.tabs.deinit(ws.gpa);
    }

    pub fn activePane(ws: *const Workspace) PaneId {
        return ws.tabs.items[ws.active_tab].active_pane;
    }

    pub fn activeTabContainsPane(ws: *const Workspace, id: PaneId) bool {
        if (ws.tabs.items.len == 0) return false;
        return ws.tabs.items[ws.active_tab].root.contains(id);
    }

    pub fn isZoomed(ws: *const Workspace) bool {
        return ws.tabs.items[ws.active_tab].zoomed;
    }

    pub fn tabBarVisible(ws: *const Workspace, tab_bar_h: i32) bool {
        if (tab_bar_h <= 0 or ws.tabs.items.len == 0) return false;
        if (ws.show_single_tab_bar or ws.tabs.items.len > 1) return true;
        return ws.tabs.items[0].pinned or ws.tabs.items[0].title != null;
    }

    pub fn paneArea(ws: *const Workspace, viewport: Rect, tab_bar_h: i32) Rect {
        const bar = if (ws.tabBarVisible(tab_bar_h)) tab_bar_h else 0;
        return .{
            .x = viewport.x,
            .y = viewport.y + bar,
            .w = viewport.w,
            .h = @max(1, viewport.h - bar),
        };
    }

    pub fn pinnedCount(ws: *const Workspace) usize {
        var n: usize = 0;
        for (ws.tabs.items) |t| {
            if (t.pinned) n += 1;
        }
        return n;
    }

    pub fn renameTab(ws: *Workspace, idx: usize, new_title: []const u8) !void {
        if (idx >= ws.tabs.items.len) return;
        const tab = &ws.tabs.items[idx];
        const next: ?[]u8 = if (new_title.len == 0) null else try ws.gpa.dupe(u8, new_title);
        if (tab.title) |old| ws.gpa.free(old);
        tab.title = next;
    }

    pub fn setTabPinned(ws: *Workspace, idx: usize, pinned: bool) usize {
        if (idx >= ws.tabs.items.len) return idx;
        if (ws.tabs.items[idx].pinned == pinned) return idx;
        const pc_before = ws.pinnedCount();
        const active_was_idx = ws.active_tab == idx;
        var tab = ws.tabs.orderedRemove(idx);
        tab.pinned = pinned;
        // Keep pinned tabs contiguous at [0 .. pinnedCount).
        const dest: usize = if (pinned)
            @min(pc_before, ws.tabs.items.len)
        else
            @min(pc_before -| 1, ws.tabs.items.len);
        ws.tabs.insert(ws.gpa, dest, tab) catch unreachable;
        if (active_was_idx) {
            ws.active_tab = dest;
        } else {
            if (idx < ws.active_tab) ws.active_tab -= 1;
            if (dest <= ws.active_tab) ws.active_tab += 1;
        }
        return dest;
    }

    pub fn togglePinTab(ws: *Workspace, idx: usize) usize {
        if (idx >= ws.tabs.items.len) return idx;
        return ws.setTabPinned(idx, !ws.tabs.items[idx].pinned);
    }

    pub fn moveTab(ws: *Workspace, from: usize, to_raw: usize) usize {
        const len = ws.tabs.items.len;
        if (from >= len or len <= 1) return from;
        const pc = ws.pinnedCount();
        const is_pinned = ws.tabs.items[from].pinned;
        const min_idx: usize = if (is_pinned) 0 else pc;
        const max_idx: usize = if (is_pinned) (if (pc > 0) pc - 1 else 0) else len - 1;
        const dest = std.math.clamp(to_raw, min_idx, max_idx);
        if (dest == from) return from;

        const active_was_from = ws.active_tab == from;
        const tab = ws.tabs.orderedRemove(from);
        ws.tabs.insert(ws.gpa, dest, tab) catch unreachable;
        if (active_was_from) {
            ws.active_tab = dest;
        } else if (from < ws.active_tab and dest >= ws.active_tab) {
            ws.active_tab -= 1;
        } else if (from > ws.active_tab and dest <= ws.active_tab) {
            ws.active_tab += 1;
        }
        return dest;
    }

    pub fn moveActiveTab(ws: *Workspace, delta: i32) bool {
        if (ws.tabs.items.len <= 1 or delta == 0) return false;
        const cur: i32 = @intCast(ws.active_tab);
        const target = std.math.clamp(cur + delta, 0, @as(i32, @intCast(ws.tabs.items.len - 1)));
        const moved = ws.moveTab(ws.active_tab, @intCast(target));
        return moved != @as(usize, @intCast(cur));
    }

    pub fn tabIndexAt(ws: *const Workspace, px: i32, viewport: Rect) ?usize {
        if (ws.tabs.items.len == 0 or viewport.w <= 0) return null;
        const tw = @max(1, @divTrunc(viewport.w, @as(i32, @intCast(ws.tabs.items.len))));
        const rel = @max(0, px - viewport.x);
        return @min(ws.tabs.items.len - 1, @as(usize, @intCast(@divTrunc(rel, tw))));
    }

    pub fn resizeActivePane(ws: *Workspace, dir: FocusDir, step: f32) bool {
        if (ws.tabs.items.len == 0) return false;
        const tab = &ws.tabs.items[ws.active_tab];
        if (tab.zoomed) return false;
        const want_dir: SplitDir = if (dir == .left or dir == .right) .horizontal else .vertical;
        const delta: f32 = if (dir == .left or dir == .up) -step else step;
        const node = tab.root.findNearestAncestorSplit(tab.active_pane, want_dir) orelse return false;
        const next = std.math.clamp(node.split.ratio + delta, 0.1, 0.9);
        if (@abs(next - node.split.ratio) < 0.0001) return false;
        node.split.ratio = next;
        return true;
    }

    pub fn hitTestDivider(ws: *Workspace, px: i32, py: i32, viewport: Rect, tab_bar_h: i32, gap: i32, half_grab: i32) ?DividerHit {
        if (ws.tabs.items.len == 0) return null;
        const tab = &ws.tabs.items[ws.active_tab];
        if (tab.zoomed) return null;
        const area = ws.paneArea(viewport, tab_bar_h);
        if (!area.contains(px, py)) return null;
        return tab.root.hitTestDivider(px, py, area, gap, half_grab);
    }

    pub fn dragDivider(hit: DividerHit, px: i32, py: i32, gap: i32) bool {
        const next: f32 = if (hit.dir == .horizontal) blk: {
            const avail = @max(1, hit.container.w - gap);
            const raw = @as(f32, @floatFromInt(px - hit.container.x)) - @as(f32, @floatFromInt(gap)) * 0.5;
            break :blk std.math.clamp(raw / @as(f32, @floatFromInt(avail)), 0.1, 0.9);
        } else blk: {
            const avail = @max(1, hit.container.h - gap);
            const raw = @as(f32, @floatFromInt(py - hit.container.y)) - @as(f32, @floatFromInt(gap)) * 0.5;
            break :blk std.math.clamp(raw / @as(f32, @floatFromInt(avail)), 0.1, 0.9);
        };
        if (@abs(next - hit.node.split.ratio) < 0.0005) return false;
        hit.node.split.ratio = next;
        return true;
    }

    pub fn newTab(ws: *Workspace, pane_id: PaneId) !void {
        const node = try ws.gpa.create(Node);
        errdefer ws.gpa.destroy(node);
        node.* = .{ .leaf = pane_id };
        try ws.tabs.append(ws.gpa, .{ .root = node, .active_pane = pane_id });
        ws.active_tab = ws.tabs.items.len - 1;
    }

    pub fn nextTab(ws: *Workspace) void {
        if (ws.tabs.items.len <= 1) return;
        ws.active_tab = (ws.active_tab + 1) % ws.tabs.items.len;
    }

    pub fn prevTab(ws: *Workspace) void {
        if (ws.tabs.items.len <= 1) return;
        ws.active_tab = if (ws.active_tab == 0) ws.tabs.items.len - 1 else ws.active_tab - 1;
    }

    pub fn selectTab(ws: *Workspace, idx: usize) void {
        if (idx < ws.tabs.items.len) ws.active_tab = idx;
    }

    pub fn split(ws: *Workspace, dir: SplitDir, new_pane_id: PaneId) !void {
        const tab = &ws.tabs.items[ws.active_tab];
        tab.zoomed = false;
        _ = try tab.root.splitLeaf(ws.gpa, tab.active_pane, dir, new_pane_id);
        tab.active_pane = new_pane_id;
    }

    pub fn toggleZoom(ws: *Workspace) void {
        const tab = &ws.tabs.items[ws.active_tab];
        if (tab.root.* == .split) tab.zoomed = !tab.zoomed else tab.zoomed = false;
    }

    pub fn focusPane(ws: *Workspace, id: PaneId) bool {
        for (ws.tabs.items, 0..) |*t, ti| {
            if (t.root.contains(id)) {
                ws.active_tab = ti;
                t.active_pane = id;
                return true;
            }
        }
        return false;
    }

    /// Removes `id` from whichever tab owns it. Returns the next active pane or null if workspace is empty.
    pub fn closePane(ws: *Workspace, id: PaneId) ?PaneId {
        for (ws.tabs.items, 0..) |*t, ti| {
            if (!t.root.contains(id)) continue;
            if (t.root.* == .leaf) {
                t.deinit(ws.gpa);
                _ = ws.tabs.orderedRemove(ti);
                if (ws.tabs.items.len == 0) return null;
                if (ws.active_tab >= ws.tabs.items.len) ws.active_tab = ws.tabs.items.len - 1;
                return ws.activePane();
            }
            if (t.root.removeLeaf(ws.gpa, id)) |rep| {
                const old = t.root;
                t.root = rep;
                ws.gpa.destroy(old);
            }
            t.zoomed = false;
            if (t.active_pane == id) t.active_pane = t.root.firstLeaf();
            return ws.activePane();
        }
        return if (ws.tabs.items.len > 0) ws.activePane() else null;
    }

    pub fn layout(ws: *const Workspace, viewport: Rect, tab_bar_h: i32, gap: i32, out: *std.ArrayList(PaneRect)) !void {
        out.clearRetainingCapacity();
        if (ws.tabs.items.len == 0) return;
        const tab = &ws.tabs.items[ws.active_tab];
        const area = ws.paneArea(viewport, tab_bar_h);
        if (tab.zoomed) {
            try out.append(ws.gpa, .{ .id = tab.active_pane, .rect = area, .focused = true });
            return;
        }
        try tab.root.collectLayout(ws.gpa, area, gap, tab.active_pane, out);
    }

    pub fn focusDir(ws: *Workspace, dir: FocusDir, viewport: Rect, tab_bar_h: i32, gap: i32) ?PaneId {
        const tab = &ws.tabs.items[ws.active_tab];
        if (tab.zoomed or tab.root.* == .leaf) return null;
        var rects: std.ArrayList(PaneRect) = .empty;
        defer rects.deinit(ws.gpa);
        ws.layout(viewport, tab_bar_h, gap, &rects) catch return null;
        var cur: ?Rect = null;
        for (rects.items) |pr| if (pr.id == tab.active_pane) {
            cur = pr.rect;
            break;
        };
        const cr = cur orelse return null;
        const cx = cr.x + @divTrunc(cr.w, 2);
        const cy = cr.y + @divTrunc(cr.h, 2);

        var best_id: ?PaneId = null;
        var best_score: i64 = std.math.maxInt(i64);
        for (rects.items) |pr| {
            if (pr.id == tab.active_pane) continue;
            const px = pr.rect.x + @divTrunc(pr.rect.w, 2);
            const py = pr.rect.y + @divTrunc(pr.rect.h, 2);
            const ok = switch (dir) {
                .left => px < cx,
                .right => px > cx,
                .up => py < cy,
                .down => py > cy,
            };
            if (!ok) continue;
            const primary: i64 = switch (dir) {
                .left, .right => @abs(px - cx),
                .up, .down => @abs(py - cy),
            };
            const secondary: i64 = switch (dir) {
                .left, .right => @abs(py - cy),
                .up, .down => @abs(px - cx),
            };
            const score = primary + secondary * 2;
            if (score < best_score) {
                best_score = score;
                best_id = pr.id;
            }
        }
        if (best_id) |bid| tab.active_pane = bid;
        return best_id;
    }

    pub fn replaceTabs(ws: *Workspace, new_tabs: []Tab, active_tab: usize) void {
        for (ws.tabs.items) |*t| t.deinit(ws.gpa);
        ws.tabs.clearRetainingCapacity();
        ws.tabs.appendSlice(ws.gpa, new_tabs) catch return;
        ws.active_tab = if (ws.tabs.items.len > 0) @min(active_tab, ws.tabs.items.len - 1) else 0;
    }

    pub fn hitTest(ws: *const Workspace, px: i32, py: i32, viewport: Rect, tab_bar_h: i32, gap: i32) HitResult {
        if (ws.tabBarVisible(tab_bar_h) and py >= viewport.y and py < viewport.y + tab_bar_h and px >= viewport.x and px < viewport.x + viewport.w) {
            if (ws.tabIndexAt(px, viewport)) |idx| return .{ .tab = idx };
        }
        var rects: std.ArrayList(PaneRect) = .empty;
        defer rects.deinit(ws.gpa);
        ws.layout(viewport, tab_bar_h, gap, &rects) catch return .none;
        for (rects.items) |pr| {
            if (pr.rect.contains(px, py)) return .{ .pane = pr.id };
        }
        return .none;
    }
};

test "mux workspace: splits, directional focus, zoom, close collapse, tabs, hitTest" {
    const gpa = std.testing.allocator;
    var ws = try Workspace.init(gpa, 1);
    defer ws.deinit();

    const vp: Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 };
    try ws.split(.horizontal, 2);
    try std.testing.expectEqual(@as(PaneId, 2), ws.activePane());
    try ws.split(.vertical, 3);
    try std.testing.expectEqual(@as(PaneId, 3), ws.activePane());

    var rects: std.ArrayList(PaneRect) = .empty;
    defer rects.deinit(gpa);
    try ws.layout(vp, 24, 2, &rects);
    try std.testing.expectEqual(@as(usize, 3), rects.items.len);

    // Focus up -> pane 2; focus left -> pane 1
    try std.testing.expectEqual(@as(?PaneId, 2), ws.focusDir(.up, vp, 24, 2));
    try std.testing.expectEqual(@as(?PaneId, 1), ws.focusDir(.left, vp, 24, 2));

    // Zoom collapses layout to 1 full-area pane
    ws.toggleZoom();
    try ws.layout(vp, 24, 2, &rects);
    try std.testing.expectEqual(@as(usize, 1), rects.items.len);
    try std.testing.expectEqual(@as(PaneId, 1), rects.items[0].id);
    ws.toggleZoom();

    // Tabs and hitTest
    try ws.newTab(4);
    try std.testing.expectEqual(@as(usize, 2), ws.tabs.items.len);
    try std.testing.expectEqual(HitResult{ .tab = 0 }, ws.hitTest(10, 5, vp, 24, 2));
    try std.testing.expectEqual(HitResult{ .tab = 1 }, ws.hitTest(500, 5, vp, 24, 2));
    ws.prevTab();
    try std.testing.expectEqual(@as(usize, 0), ws.active_tab);
    try std.testing.expectEqual(HitResult{ .pane = 1 }, ws.hitTest(100, 100, vp, 24, 2));

    // Close panes cleanly
    try std.testing.expect(ws.closePane(2) != null);
    try std.testing.expect(ws.closePane(3) != null);
    try std.testing.expect(ws.closePane(1) != null);
    try std.testing.expectEqual(@as(usize, 1), ws.tabs.items.len);
    try std.testing.expectEqual(@as(?PaneId, null), ws.closePane(4));
}

test "mux resize (nested splits + divider drag) and tab rename/pin/reorder" {
    const gpa = std.testing.allocator;
    var ws = try Workspace.init(gpa, 1);
    defer ws.deinit();
    ws.show_single_tab_bar = true;
    const vp: Rect = .{ .x = 0, .y = 0, .w = 1002, .h = 624 };

    // 3-level nested split: H(1, V(2, H(3, 4)))
    try ws.split(.horizontal, 2);
    try ws.split(.vertical, 3);
    try ws.split(.horizontal, 4);
    try std.testing.expectEqual(@as(PaneId, 4), ws.activePane());

    // Keyboard resize targets nearest matching ancestor split (inner H for left/right, V for up/down)
    try std.testing.expect(ws.resizeActivePane(.left, 0.15));
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), ws.tabs.items[0].root.split.b.split.b.split.ratio, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.50), ws.tabs.items[0].root.split.ratio, 0.001);
    try std.testing.expect(ws.resizeActivePane(.down, 0.20));
    try std.testing.expectApproxEqAbs(@as(f32, 0.70), ws.tabs.items[0].root.split.b.split.ratio, 0.001);

    // Clamp at [0.1, 0.9]
    for (0..10) |_| _ = ws.resizeActivePane(.left, 0.20);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), ws.tabs.items[0].root.split.b.split.b.split.ratio, 0.001);

    // Zoomed resize is a no-op
    ws.toggleZoom();
    try std.testing.expect(!ws.resizeActivePane(.right, 0.10));
    try std.testing.expectEqual(@as(?DividerHit, null), ws.hitTestDivider(500, 300, vp, 24, 2, 4));
    ws.toggleZoom();

    // Divider drag on outer horizontal divider (x ~ 500)
    const outer_hit = ws.hitTestDivider(500, 100, vp, 24, 2, 4).?;
    try std.testing.expectEqual(SplitDir.horizontal, outer_hit.dir);
    try std.testing.expect(Workspace.dragDivider(outer_hit, 301, 100, 2));
    try std.testing.expectApproxEqAbs(@as(f32, 0.30), ws.tabs.items[0].root.split.ratio, 0.005);

    // Divider drag on inner vertical divider inside right half (x > 302, y = 24 + round(598 * 0.70) = 443)
    const inner_hit = ws.hitTestDivider(600, 443, vp, 24, 2, 4).?;
    try std.testing.expectEqual(SplitDir.vertical, inner_hit.dir);
    try std.testing.expect(Workspace.dragDivider(inner_hit, 600, 324, 2));
    try std.testing.expectApproxEqAbs(@as(f32, 0.50), ws.tabs.items[0].root.split.b.split.ratio, 0.01);

    // Tabs: rename, pin (stays contiguous on left), reorder (respects pinned partition)
    try ws.newTab(10);
    try ws.newTab(20);
    try ws.renameTab(0, "Main");
    try ws.renameTab(1, "Build");
    try ws.renameTab(2, "Logs");
    try std.testing.expectEqualStrings("Build", ws.tabs.items[1].title.?);

    // Pin tab 2 ("Logs") -> moves to index 0, active_tab follows to 0
    ws.selectTab(2);
    const pinned_idx = ws.togglePinTab(2);
    try std.testing.expectEqual(@as(usize, 0), pinned_idx);
    try std.testing.expectEqual(@as(usize, 0), ws.active_tab);
    try std.testing.expect(ws.tabs.items[0].pinned);
    try std.testing.expectEqualStrings("Logs", ws.tabs.items[0].title.?);

    // Pinned tab cannot be moved into unpinned partition
    try std.testing.expect(!ws.moveActiveTab(1));
    try std.testing.expectEqual(@as(usize, 0), ws.active_tab);

    // Unpinned tabs can reorder among themselves but cannot cross before pinned tab
    ws.selectTab(2); // "Build"
    try std.testing.expect(ws.moveActiveTab(-1));
    try std.testing.expectEqual(@as(usize, 1), ws.active_tab);
    try std.testing.expectEqualStrings("Build", ws.tabs.items[1].title.?);
    try std.testing.expect(!ws.moveActiveTab(-1)); // blocked by pinned tab at 0

    // Empty rename clears custom title
    try ws.renameTab(1, "");
    try std.testing.expectEqual(@as(?[]u8, null), ws.tabs.items[1].title);

    // Unpin tab 0
    _ = ws.togglePinTab(0);
    try std.testing.expectEqual(@as(usize, 0), ws.pinnedCount());

    // activeTabContainsPane tracks membership in the active tab only
    ws.selectTab(0);
    try std.testing.expect(ws.activeTabContainsPane(20));
    try std.testing.expect(!ws.activeTabContainsPane(10));
}
