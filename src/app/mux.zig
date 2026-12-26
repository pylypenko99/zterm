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

    fn deinit(t: *Tab, gpa: std.mem.Allocator) void {
        t.root.destroy(gpa);
    }
};

pub const Workspace = struct {
    gpa: std.mem.Allocator,
    tabs: std.ArrayList(Tab) = .empty,
    active_tab: usize = 0,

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

    pub fn isZoomed(ws: *const Workspace) bool {
        return ws.tabs.items[ws.active_tab].zoomed;
    }

    pub fn paneArea(ws: *const Workspace, viewport: Rect, tab_bar_h: i32) Rect {
        const bar = if (ws.tabs.items.len > 1) tab_bar_h else 0;
        return .{
            .x = viewport.x,
            .y = viewport.y + bar,
            .w = viewport.w,
            .h = @max(1, viewport.h - bar),
        };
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
        if (ws.tabs.items.len > 1 and py >= viewport.y and py < viewport.y + tab_bar_h and px >= viewport.x and px < viewport.x + viewport.w) {
            const tw = @max(1, @divTrunc(viewport.w, @as(i32, @intCast(ws.tabs.items.len))));
            const idx: usize = @min(ws.tabs.items.len - 1, @as(usize, @intCast(@divTrunc(px - viewport.x, tw))));
            return .{ .tab = idx };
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
