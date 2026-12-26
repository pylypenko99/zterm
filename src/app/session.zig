//! Platform-independent session serialization & parsing (tabs, binary split trees, ratios, zoom, CWDs).
const std = @import("std");
const mux = @import("mux.zig");

pub const version = "1";

pub const SavedNode = union(enum) {
    leaf: struct {
        id: usize,
        cwd: []u8,
    },
    split: struct {
        dir: mux.SplitDir,
        ratio: f32,
        a: *SavedNode,
        b: *SavedNode,
    },

    pub fn deinit(n: *SavedNode, gpa: std.mem.Allocator) void {
        switch (n.*) {
            .leaf => |lf| gpa.free(lf.cwd),
            .split => |sp| {
                sp.a.deinit(gpa);
                sp.b.deinit(gpa);
            },
        }
        gpa.destroy(n);
    }
};

pub const SavedTab = struct {
    root: *SavedNode,
    active_pane_idx: usize,
    zoomed: bool,
    pinned: bool = false,
    title: ?[]u8 = null,

    pub fn deinit(t: *SavedTab, gpa: std.mem.Allocator) void {
        t.root.deinit(gpa);
        if (t.title) |s| gpa.free(s);
    }
};

pub const SavedSession = struct {
    active_tab: usize = 0,
    tabs: std.ArrayList(SavedTab) = .empty,

    pub fn deinit(s: *SavedSession, gpa: std.mem.Allocator) void {
        for (s.tabs.items) |*t| t.deinit(gpa);
        s.tabs.deinit(gpa);
    }
};

/// Whether a new window loads the saved session. A window opened to run a command never does:
/// restoring replaces its pane, so the command would be lost.
pub fn shouldRestore(requested: bool, auto: bool, has_command: bool) bool {
    return (requested or auto) and !has_command;
}

/// Whether closing a window saves its session. A window opened to run a command must not
/// overwrite the session of the user's main window.
pub fn shouldAutosave(auto: bool, has_command: bool, panes: usize) bool {
    return auto and !has_command and panes > 0;
}

test "a window that runs a command neither restores nor overwrites the session" {
    const expect = std.testing.expect;
    // zterm -e cmd, with save_session = true or --restore-session
    try expect(!shouldRestore(false, true, true));
    try expect(!shouldRestore(true, false, true));
    try expect(!shouldAutosave(true, true, 1));
    // Plain zterm
    try expect(shouldRestore(false, true, false));
    try expect(shouldRestore(true, false, false));
    try expect(!shouldRestore(false, false, false));
    try expect(shouldAutosave(true, false, 1));
    try expect(!shouldAutosave(true, false, 0));
    try expect(!shouldAutosave(false, false, 1));
}

pub const GetCwdFn = *const fn (ctx: ?*anyopaque, pane_id: mux.PaneId, gpa: std.mem.Allocator) ?[]u8;

fn writeEscaped(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |b| switch (b) {
        '\\' => try out.appendSlice(gpa, "\\\\"),
        '\n' => try out.appendSlice(gpa, "\\n"),
        '\r' => try out.appendSlice(gpa, "\\r"),
        else => try out.append(gpa, b),
    };
}

fn unescape(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            switch (s[i]) {
                'n' => try out.append(gpa, '\n'),
                'r' => try out.append(gpa, '\r'),
                '\\' => try out.append(gpa, '\\'),
                else => try out.append(gpa, s[i]),
            }
            i += 1;
        } else {
            try out.append(gpa, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

fn writeNode(
    gpa: std.mem.Allocator,
    node: *const mux.Node,
    ctx: ?*anyopaque,
    getCwd: GetCwdFn,
    id_map: *std.AutoHashMapUnmanaged(mux.PaneId, usize),
    next_idx: *usize,
    out: *std.ArrayList(u8),
) !void {
    switch (node.*) {
        .leaf => |pid| {
            const idx = next_idx.*;
            next_idx.* += 1;
            try id_map.put(gpa, pid, idx);
            const head = try std.fmt.allocPrint(gpa, "leaf id={d} cwd=", .{idx});
            defer gpa.free(head);
            try out.appendSlice(gpa, head);
            if (getCwd(ctx, pid, gpa)) |cwd| {
                defer gpa.free(cwd);
                try writeEscaped(gpa, out, cwd);
            }
            try out.append(gpa, '\n');
        },
        .split => |sp| {
            const d: u8 = if (sp.dir == .vertical) 'v' else 'h';
            const r = std.math.clamp(sp.ratio, 0.1, 0.9);
            const line = try std.fmt.allocPrint(gpa, "split {c} {d:.4}\n", .{ d, r });
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
            try writeNode(gpa, sp.a, ctx, getCwd, id_map, next_idx, out);
            try writeNode(gpa, sp.b, ctx, getCwd, id_map, next_idx, out);
        },
    }
}

fn indexActivePane(node: *const mux.Node, target: mux.PaneId, next_idx: *usize) ?usize {
    switch (node.*) {
        .leaf => |pid| {
            const idx = next_idx.*;
            next_idx.* += 1;
            return if (pid == target) idx else null;
        },
        .split => |sp| {
            if (indexActivePane(sp.a, target, next_idx)) |found| return found;
            return indexActivePane(sp.b, target, next_idx);
        },
    }
}

pub fn serialize(
    gpa: std.mem.Allocator,
    ws: *const mux.Workspace,
    ctx: ?*anyopaque,
    getCwd: GetCwdFn,
    out: *std.ArrayList(u8),
) !void {
    const hdr = try std.fmt.allocPrint(gpa, "zterm-session {s}\nactive_tab {d}\n", .{ version, ws.active_tab });
    defer gpa.free(hdr);
    try out.appendSlice(gpa, hdr);

    var id_map: std.AutoHashMapUnmanaged(mux.PaneId, usize) = .empty;
    defer id_map.deinit(gpa);

    for (ws.tabs.items) |tab| {
        var scan_idx: usize = 0;
        const active_idx = indexActivePane(tab.root, tab.active_pane, &scan_idx) orelse 0;
        const thdr = try std.fmt.allocPrint(gpa, "tab active={d} zoomed={d} pinned={d}", .{ active_idx, @intFromBool(tab.zoomed), @intFromBool(tab.pinned) });
        defer gpa.free(thdr);
        try out.appendSlice(gpa, thdr);
        if (tab.title) |t| if (t.len > 0) {
            try out.appendSlice(gpa, " title=");
            try writeEscaped(gpa, out, t);
        };
        try out.append(gpa, '\n');
        var next_idx: usize = 0;
        try writeNode(gpa, tab.root, ctx, getCwd, &id_map, &next_idx, out);
        try out.appendSlice(gpa, "end\n");
    }
}

const ParseError = error{ InvalidSession, OutOfMemory };

fn parseNode(gpa: std.mem.Allocator, lines: *std.mem.SplitIterator(u8, .scalar)) ParseError!*SavedNode {
    const raw = lines.next() orelse return error.InvalidSession;
    const line = std.mem.trimEnd(u8, raw, "\r");
    if (std.mem.startsWith(u8, line, "split ")) {
        var it = std.mem.tokenizeScalar(u8, line["split ".len..], ' ');
        const dir_s = it.next() orelse return error.InvalidSession;
        const ratio_s = it.next() orelse return error.InvalidSession;
        const dir: mux.SplitDir = if (std.mem.eql(u8, dir_s, "h"))
            .horizontal
        else if (std.mem.eql(u8, dir_s, "v"))
            .vertical
        else
            return error.InvalidSession;
        const ratio = std.fmt.parseFloat(f32, ratio_s) catch return error.InvalidSession;
        if (std.math.isNan(ratio) or ratio < 0.05 or ratio > 0.95) return error.InvalidSession;
        const a = try parseNode(gpa, lines);
        errdefer a.deinit(gpa);
        const b = try parseNode(gpa, lines);
        errdefer b.deinit(gpa);
        const node = try gpa.create(SavedNode);
        node.* = .{ .split = .{ .dir = dir, .ratio = ratio, .a = a, .b = b } };
        return node;
    } else if (std.mem.startsWith(u8, line, "leaf ")) {
        const rest = line["leaf ".len..];
        const cwd_marker = std.mem.find(u8, rest, " cwd=") orelse return error.InvalidSession;
        const id_part = rest[0..cwd_marker];
        if (!std.mem.startsWith(u8, id_part, "id=")) return error.InvalidSession;
        const id = std.fmt.parseInt(usize, id_part["id=".len..], 10) catch return error.InvalidSession;
        const cwd = try unescape(gpa, rest[cwd_marker + " cwd=".len ..]);
        errdefer gpa.free(cwd);
        const node = try gpa.create(SavedNode);
        node.* = .{ .leaf = .{ .id = id, .cwd = cwd } };
        return node;
    }
    return error.InvalidSession;
}

pub fn parse(gpa: std.mem.Allocator, text: []const u8) ParseError!SavedSession {
    var sess: SavedSession = .{};
    errdefer sess.deinit(gpa);

    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = std.mem.trimEnd(u8, lines.next() orelse return error.InvalidSession, "\r");
    if (!std.mem.eql(u8, first, "zterm-session " ++ version)) return error.InvalidSession;

    const at_line = std.mem.trimEnd(u8, lines.next() orelse return error.InvalidSession, "\r");
    if (!std.mem.startsWith(u8, at_line, "active_tab ")) return error.InvalidSession;
    sess.active_tab = std.fmt.parseInt(usize, at_line["active_tab ".len..], 10) catch return error.InvalidSession;

    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (!std.mem.startsWith(u8, line, "tab ")) return error.InvalidSession;
        var active_idx: usize = 0;
        var zoomed = false;
        var pinned = false;
        var title: ?[]u8 = null;
        errdefer if (title) |t| gpa.free(t);
        const body = line["tab ".len..];
        const attrs = if (std.mem.find(u8, body, " title=")) |ti| blk: {
            const raw_title = body[ti + " title=".len ..];
            if (raw_title.len > 0) title = try unescape(gpa, raw_title);
            break :blk body[0..ti];
        } else body;
        var it = std.mem.tokenizeScalar(u8, attrs, ' ');
        while (it.next()) |tok| {
            if (std.mem.startsWith(u8, tok, "active=")) {
                active_idx = std.fmt.parseInt(usize, tok["active=".len..], 10) catch return error.InvalidSession;
            } else if (std.mem.startsWith(u8, tok, "zoomed=")) {
                zoomed = std.mem.eql(u8, tok["zoomed=".len..], "1");
            } else if (std.mem.startsWith(u8, tok, "pinned=")) {
                pinned = std.mem.eql(u8, tok["pinned=".len..], "1");
            }
        }
        const root = try parseNode(gpa, &lines);
        errdefer root.deinit(gpa);
        const end_line = std.mem.trimEnd(u8, lines.next() orelse return error.InvalidSession, "\r");
        if (!std.mem.eql(u8, end_line, "end")) return error.InvalidSession;
        try sess.tabs.append(gpa, .{
            .root = root,
            .active_pane_idx = active_idx,
            .zoomed = zoomed,
            .pinned = pinned,
            .title = title,
        });
    }
    if (sess.tabs.items.len == 0) return error.InvalidSession;
    if (sess.active_tab >= sess.tabs.items.len) sess.active_tab = 0;
    return sess;
}

test "session serialize and parse round-trip with nested splits, ratios, zoom, and UTF-8 cwds" {
    const gpa = std.testing.allocator;
    var ws = try mux.Workspace.init(gpa, 10);
    defer ws.deinit();
    try ws.split(.horizontal, 20);
    ws.tabs.items[0].root.split.ratio = 0.35;
    try ws.split(.vertical, 30);
    ws.tabs.items[0].zoomed = true;
    try ws.newTab(40);
    ws.active_tab = 0;

    const getCwd = struct {
        fn f(_: ?*anyopaque, pid: mux.PaneId, g: std.mem.Allocator) ?[]u8 {
            return switch (pid) {
                10 => g.dupe(u8, "/home/user/My Projects") catch null,
                20 => g.dupe(u8, "/tmp/a\\b") catch null,
                30 => g.dupe(u8, "/home/user/тест") catch null,
                40 => g.dupe(u8, "/var/log") catch null,
                else => null,
            };
        }
    }.f;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try serialize(gpa, &ws, null, getCwd, &buf);

    var parsed = try parse(gpa, buf.items);
    defer parsed.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), parsed.active_tab);
    try std.testing.expectEqual(@as(usize, 2), parsed.tabs.items.len);
    const t0 = parsed.tabs.items[0];
    try std.testing.expect(t0.zoomed);
    try std.testing.expectEqual(@as(usize, 2), t0.active_pane_idx);
    try std.testing.expectEqual(mux.SplitDir.horizontal, t0.root.split.dir);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), t0.root.split.ratio, 0.001);
    try std.testing.expectEqualStrings("/home/user/My Projects", t0.root.split.a.leaf.cwd);
    try std.testing.expectEqual(mux.SplitDir.vertical, t0.root.split.b.split.dir);
    try std.testing.expectEqualStrings("/tmp/a\\b", t0.root.split.b.split.a.leaf.cwd);
    try std.testing.expectEqualStrings("/home/user/тест", t0.root.split.b.split.b.leaf.cwd);
    try std.testing.expectEqualStrings("/var/log", parsed.tabs.items[1].root.leaf.cwd);

    // Malformed inputs fail cleanly without leaking
    try std.testing.expectError(error.InvalidSession, parse(gpa, ""));
    try std.testing.expectError(error.InvalidSession, parse(gpa, "zterm-session 99\nactive_tab 0\n"));
    try std.testing.expectError(error.InvalidSession, parse(gpa, "zterm-session 1\nactive_tab 0\ntab active=0 zoomed=0\nsplit x 0.5\n"));
    try std.testing.expectError(error.InvalidSession, parse(gpa, "zterm-session 1\nactive_tab 0\ntab active=0 zoomed=0\nleaf id=0 cwd=/tmp\n"));
    try std.testing.expectError(error.InvalidSession, parse(gpa, "zterm-session 1\nactive_tab 0\ntab active=0 zoomed=0\nsplit h 9.9\nleaf id=0 cwd=/a\nleaf id=1 cwd=/b\nend\n"));
}

test "session round-trip preserves tab order, pinned flags, UTF-8 titles, and legacy v1 compat" {
    const gpa = std.testing.allocator;
    var ws = try mux.Workspace.init(gpa, 1);
    defer ws.deinit();
    try ws.split(.horizontal, 2);
    ws.tabs.items[0].root.split.ratio = 0.25;
    try ws.split(.vertical, 3);
    ws.tabs.items[0].root.split.b.split.ratio = 0.72;
    try ws.newTab(4);
    try ws.renameTab(0, "Work \\ Тест");
    try ws.renameTab(1, "Pinned Logs");
    _ = ws.togglePinTab(1); // Moves to index 0

    const noCwd = struct {
        fn f(_: ?*anyopaque, _: mux.PaneId, _: std.mem.Allocator) ?[]u8 {
            return null;
        }
    }.f;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try serialize(gpa, &ws, null, noCwd, &buf);

    var parsed = try parse(gpa, buf.items);
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), parsed.tabs.items.len);
    try std.testing.expect(parsed.tabs.items[0].pinned);
    try std.testing.expectEqualStrings("Pinned Logs", parsed.tabs.items[0].title.?);
    try std.testing.expect(!parsed.tabs.items[1].pinned);
    try std.testing.expectEqualStrings("Work \\ Тест", parsed.tabs.items[1].title.?);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), parsed.tabs.items[1].root.split.ratio, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.72), parsed.tabs.items[1].root.split.b.split.ratio, 0.001);

    // Legacy v1 session without pinned= or title= parses cleanly
    var legacy = try parse(gpa, "zterm-session 1\nactive_tab 0\ntab active=0 zoomed=0\nleaf id=0 cwd=/tmp\nend\n");
    defer legacy.deinit(gpa);
    try std.testing.expect(!legacy.tabs.items[0].pinned);
    try std.testing.expectEqual(@as(?[]u8, null), legacy.tabs.items[0].title);
}
