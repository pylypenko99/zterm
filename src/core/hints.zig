//! Extended QuickSelect hints detector: URLs, file paths (+ :line[:col]), git SHAs,
//! IPv4/IPv6 addresses, and UUIDs across wrapped logical lines.
const std = @import("std");
const Terminal = @import("terminal.zig").Terminal;
const url = @import("url.zig");
const Regex = @import("regex.zig").Regex;

pub const Span = url.Span;
pub const hint_labels = url.hint_labels;

pub const Kind = enum(u8) { url, path, git_sha, ip, uuid, custom };
pub const Filter = enum(u8) { urls_only, all };
pub const RuleAction = enum(u8) { copy, open, command };

pub const CustomRule = struct {
    regex: []const u8,
    action: RuleAction = .copy,
    command: []const []const u8 = &.{},
};

pub const Options = struct {
    urls: bool = true,
    paths: bool = true,
    git_sha: bool = true,
    ips: bool = true,
    uuids: bool = true,
    alphabet: []const u8 = hint_labels,
    rules: []const CustomRule = &.{},
};

pub const Hit = struct {
    label: u8,
    span: Span,
    kind: Kind,
    text: []u8,
    action: RuleAction = .copy,
    command: []const []const u8 = &.{},
};

pub fn clearHits(gpa: std.mem.Allocator, list: *std.ArrayList(Hit)) void {
    for (list.items) |h| gpa.free(h.text);
    list.clearRetainingCapacity();
}

const Candidate = struct {
    start: usize,
    end: usize,
    span: Span,
    kind: Kind,
    owned_text: ?[]u8 = null,
    action: RuleAction = .copy,
    command: []const []const u8 = &.{},
};

fn isHex(b: u8) bool {
    return (b >= '0' and b <= '9') or (b >= 'a' and b <= 'f') or (b >= 'A' and b <= 'F');
}

fn isLowerHex(b: u8) bool {
    return (b >= '0' and b <= '9') or (b >= 'a' and b <= 'f');
}

fn isWordChar(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

fn isPathChar(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or switch (b) {
        '/', '.', '_', '-', '~', '+', '@' => true,
        else => false,
    };
}

fn isPathBoundary(b: u8) bool {
    return switch (b) {
        ' ', '\t', '(', '[', '{', '<', '\'', '"', '`', '=', ',', ';', ':' => true,
        else => false,
    };
}

fn overlaps(items: []const Candidate, start: usize, end: usize) bool {
    for (items) |c| {
        if (start < c.end and end > c.start) return true;
    }
    return false;
}

fn hasSpan(items: []const Hit, start: url.Span) bool {
    for (items) |it| {
        if (it.span.start.row == start.start.row and it.span.start.x == start.start.x) return true;
    }
    return false;
}

fn isUuidAt(s: []const u8, i: usize) bool {
    if (i + 36 > s.len) return false;
    if (i > 0 and isWordChar(s[i - 1])) return false;
    if (i + 36 < s.len and isWordChar(s[i + 36])) return false;
    const dashes = [_]usize{ 8, 13, 18, 23 };
    var di: usize = 0;
    for (0..36) |k| {
        if (di < dashes.len and k == dashes[di]) {
            if (s[i + k] != '-') return false;
            di += 1;
        } else {
            if (!isHex(s[i + k])) return false;
        }
    }
    return true;
}

fn parseIpv4End(s: []const u8, start: usize) ?usize {
    if (start > 0 and (std.ascii.isAlphanumeric(s[start - 1]) or s[start - 1] == '.')) return null;
    var i = start;
    var octets: usize = 0;
    while (octets < 4) : (octets += 1) {
        if (octets > 0) {
            if (i >= s.len or s[i] != '.') return null;
            i += 1;
        }
        const d0 = i;
        while (i < s.len and std.ascii.isDigit(s[i]) and i - d0 < 4) : (i += 1) {}
        if (i == d0 or i - d0 > 3) return null;
        const val = std.fmt.parseInt(u16, s[d0..i], 10) catch return null;
        if (val > 255) return null;
    }
    if (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '.')) return null;
    // Optional :port
    if (i + 1 < s.len and s[i] == ':' and std.ascii.isDigit(s[i + 1])) {
        const p0 = i + 1;
        var p1 = p0;
        while (p1 < s.len and std.ascii.isDigit(s[p1]) and p1 - p0 < 6) : (p1 += 1) {}
        if (p1 - p0 <= 5) {
            if (std.fmt.parseInt(u32, s[p0..p1], 10)) |port| {
                if (port > 0 and port <= 65535) i = p1;
            } else |_| {}
        }
    }
    return i;
}

fn parseIpv6End(s: []const u8, start: usize) ?usize {
    if (start > 0 and (isHex(s[start - 1]) or s[start - 1] == ':')) return null;
    var i = start;
    var colons: usize = 0;
    var double_colon = false;
    var groups: usize = 0;
    while (i < s.len) {
        if (s[i] == ':') {
            if (i + 1 < s.len and s[i + 1] == ':') {
                if (double_colon) return null;
                double_colon = true;
                colons += 2;
                i += 2;
            } else {
                colons += 1;
                i += 1;
            }
            continue;
        }
        const g0 = i;
        while (i < s.len and isHex(s[i]) and i - g0 < 5) : (i += 1) {}
        if (i == g0) break;
        if (i - g0 > 4) return null;
        groups += 1;
        if (i >= s.len or s[i] != ':') break;
    }
    if (!double_colon and groups != 8) return null;
    if (double_colon and (colons < 2 or groups > 7)) return null;
    if (i == start or (i == start + 2 and double_colon and groups == 0)) return null;
    if (groups == 0 and !std.mem.eql(u8, s[start..i], "::")) return null;
    if (i < s.len and (isWordChar(s[i]) or s[i] == '.')) return null;
    return i;
}

fn parsePathEnd(s: []const u8, start: usize) ?usize {
    if (start > 0 and !isPathBoundary(s[start - 1])) return null;
    const first = s[start];
    const has_prefix = first == '/' or
        (first == '~' and start + 1 < s.len and s[start + 1] == '/') or
        (first == '.' and start + 1 < s.len and (s[start + 1] == '/' or (s[start + 1] == '.' and start + 2 < s.len and s[start + 2] == '/')));
    if (!has_prefix and !std.ascii.isAlphanumeric(first) and first != '_') return null;

    var i = start;
    var has_slash = false;
    var has_dot_ext = false;
    var last_slash: usize = start;
    while (i < s.len and isPathChar(s[i])) : (i += 1) {
        if (s[i] == '/') {
            has_slash = true;
            last_slash = i;
        }
    }
    // Trim trailing punctuation not part of path
    while (i > start and (s[i - 1] == '.' or s[i - 1] == ',' or s[i - 1] == ';' or s[i - 1] == ':' or s[i - 1] == '!')) {
        i -= 1;
    }
    if (i <= start + 1) return null;
    if (std.mem.findScalar(u8, s[last_slash..i], '.')) |rel| {
        const ext = s[last_slash + rel + 1 .. i];
        if (ext.len >= 1 and ext.len <= 8) has_dot_ext = true;
    }
    // Reject bare "//" or single words without slash.
    if (!has_slash) return null;
    if (s[start] == '/' and s[start + 1] == '/') return null;
    if (!has_prefix and !has_dot_ext and s[i - 1] == '/') return null;
    // Reject URL-like "foo:/"
    if (i < s.len and s[i] == ':' and i + 1 < s.len and s[i + 1] == '/') return null;

    // Optional :line[:col]
    var end = i;
    if (end + 1 < s.len and s[end] == ':' and std.ascii.isDigit(s[end + 1])) {
        var j = end + 1;
        while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {}
        end = j;
        if (end + 1 < s.len and s[end] == ':' and std.ascii.isDigit(s[end + 1])) {
            var k = end + 1;
            while (k < s.len and std.ascii.isDigit(s[k])) : (k += 1) {}
            end = k;
        }
    }
    return end;
}

fn parseGitShaEnd(s: []const u8, start: usize) ?usize {
    if (start > 0 and isWordChar(s[start - 1])) return null;
    var i = start;
    var has_digit = false;
    var has_alpha = false;
    while (i < s.len and isLowerHex(s[i])) : (i += 1) {
        if (s[i] >= '0' and s[i] <= '9') has_digit = true else has_alpha = true;
    }
    const len = i - start;
    if (len < 7 or len > 40) return null;
    if (!has_digit or !has_alpha) return null;
    if (i < s.len and isWordChar(s[i])) return null;
    return i;
}

fn cmpCandidate(_: void, a: Candidate, b: Candidate) bool {
    return a.start < b.start;
}

pub fn collect(
    gpa: std.mem.Allocator,
    t: *Terminal,
    first_abs: usize,
    lines: usize,
    filter: Filter,
    out: *std.ArrayList(Hit),
) !void {
    return collectWithOptions(gpa, t, first_abs, lines, filter, .{}, out);
}

pub fn collectWithOptions(
    gpa: std.mem.Allocator,
    t: *Terminal,
    first_abs: usize,
    lines: usize,
    filter: Filter,
    opts: Options,
    out: *std.ArrayList(Hit),
) !void {
    clearHits(gpa, out);
    const alpha = if (opts.alphabet.len > 0) opts.alphabet else hint_labels;
    if (filter == .urls_only) {
        if (!opts.urls) return;
        var uh: std.ArrayList(url.VisibleHit) = .empty;
        defer {
            url.clearVisibleHits(gpa, &uh);
            uh.deinit(gpa);
        }
        try url.collectVisible(gpa, t, first_abs, lines, &uh);
        for (uh.items) |h| {
            if (out.items.len >= alpha.len) break;
            try out.append(gpa, .{
                .label = alpha[out.items.len],
                .span = h.span,
                .kind = .url,
                .text = try gpa.dupe(u8, h.uri),
            });
        }
        return;
    }

    const g = t.screen();
    if (first_abs >= g.len) return;
    const end_abs = @min(first_abs + lines, g.len);

    var r = first_abs;
    while (r < end_abs and out.items.len < alpha.len) {
        var ll = try url.buildLogicalLine(gpa, g, r);
        defer ll.deinit(gpa);
        const s = ll.text.items;

        var cands: std.ArrayList(Candidate) = .empty;
        defer {
            for (cands.items) |c| if (c.owned_text) |ot| gpa.free(ot);
            cands.deinit(gpa);
        }

        // 1. OSC 8 hyperlinks
        if (opts.urls) {
            var lr = ll.start_row;
            while (lr <= ll.end_row and out.items.len < alpha.len) : (lr += 1) {
                const row = g.abs(lr);
                const row_id = g.evicted + lr;
                const limit = @min(row.used, row.cells.len);
                var x: usize = 0;
                while (x < limit and out.items.len < alpha.len) : (x += 1) {
                    const link_id = t.extras.get(row.cellAt(x).extra).link;
                    if (link_id == 0) continue;
                    const uri = t.linkUri(link_id) orelse continue;
                    if (!url.isAllowedScheme(uri)) continue;
                    const span = url.expandOsc8Span(t, g, .{ .row = row_id, .x = x }, link_id);
                    if (!hasSpan(out.items, span)) {
                        try out.append(gpa, .{
                            .label = alpha[out.items.len],
                            .span = span,
                            .kind = .url,
                            .text = try gpa.dupe(u8, uri),
                        });
                    }
                    if (span.end.row == row_id) x = span.end.x;
                }
            }

            // 2. Plain URLs (highest priority)
            var umatches: std.ArrayList(url.PlainMatch) = .empty;
            defer umatches.deinit(gpa);
            try url.scanPlainMatches(gpa, &ll, &umatches);
            for (umatches.items) |m| {
                var ubuf: std.ArrayList(u8) = .empty;
                defer ubuf.deinit(gpa);
                try url.writeNormalizedUri(gpa, &ubuf, s[m.byte_start..m.byte_end], m.is_www);
                if (!url.isAllowedScheme(ubuf.items)) continue;
                try cands.append(gpa, .{
                    .start = m.byte_start,
                    .end = m.byte_end,
                    .span = m.span,
                    .kind = .url,
                    .owned_text = try gpa.dupe(u8, ubuf.items),
                });
            }
        }

        // 2b. Custom regex rules (high priority, before generic paths/SHAs)
        for (opts.rules) |rule| {
            const re = Regex.compile(rule.regex, true) catch continue;
            var i: usize = 0;
            while (i < s.len) {
                if (re.matchAt(s, i)) |e| {
                    if (e > i and !overlaps(cands.items, i, e)) {
                        try cands.append(gpa, .{
                            .start = i,
                            .end = e,
                            .span = .{ .start = ll.map.items[i], .end = ll.map.items[e - 1] },
                            .kind = .custom,
                            .action = rule.action,
                            .command = rule.command,
                        });
                        i = e;
                        continue;
                    }
                }
                i += 1;
            }
        }

        // 3. UUIDs
        if (opts.uuids) {
            var i: usize = 0;
            while (i + 36 <= s.len) : (i += 1) {
                if (!isUuidAt(s, i)) continue;
                if (!overlaps(cands.items, i, i + 36)) {
                    try cands.append(gpa, .{ .start = i, .end = i + 36, .span = .{ .start = ll.map.items[i], .end = ll.map.items[i + 35] }, .kind = .uuid });
                    i += 35;
                }
            }
        }

        // 4. File paths (+ optional :line[:col])
        if (opts.paths) {
            var i: usize = 0;
            while (i < s.len) : (i += 1) {
                if (parsePathEnd(s, i)) |e| {
                    if (!overlaps(cands.items, i, e)) {
                        try cands.append(gpa, .{ .start = i, .end = e, .span = .{ .start = ll.map.items[i], .end = ll.map.items[e - 1] }, .kind = .path });
                        i = e - 1;
                    }
                }
            }
        }

        // 5. IPv4 / IPv6
        if (opts.ips) {
            var i: usize = 0;
            while (i < s.len) : (i += 1) {
                if (parseIpv4End(s, i)) |e| {
                    if (!overlaps(cands.items, i, e)) {
                        try cands.append(gpa, .{ .start = i, .end = e, .span = .{ .start = ll.map.items[i], .end = ll.map.items[e - 1] }, .kind = .ip });
                        i = e - 1;
                        continue;
                    }
                }
                if (parseIpv6End(s, i)) |e| {
                    if (!overlaps(cands.items, i, e)) {
                        try cands.append(gpa, .{ .start = i, .end = e, .span = .{ .start = ll.map.items[i], .end = ll.map.items[e - 1] }, .kind = .ip });
                        i = e - 1;
                    }
                }
            }
        }

        // 6. Git SHAs
        if (opts.git_sha) {
            var i: usize = 0;
            while (i < s.len) : (i += 1) {
                if (parseGitShaEnd(s, i)) |e| {
                    if (!overlaps(cands.items, i, e)) {
                        try cands.append(gpa, .{ .start = i, .end = e, .span = .{ .start = ll.map.items[i], .end = ll.map.items[e - 1] }, .kind = .git_sha });
                        i = e - 1;
                    }
                }
            }
        }

        std.mem.sort(Candidate, cands.items, {}, cmpCandidate);
        for (cands.items) |*c| {
            if (out.items.len >= alpha.len) break;
            if (hasSpan(out.items, c.span)) continue;
            const txt = if (c.owned_text) |ot| blk: {
                c.owned_text = null;
                break :blk ot;
            } else try gpa.dupe(u8, s[c.start..c.end]);
            try out.append(gpa, .{
                .label = alpha[out.items.len],
                .span = c.span,
                .kind = c.kind,
                .text = txt,
                .action = c.action,
                .command = c.command,
            });
        }

        r = ll.end_row + 1;
    }
}

test "hints detect URLs, paths, git SHAs, IPs, and UUIDs without overlaps" {
    const gpa = std.testing.allocator;
    const Parser = @import("parser.zig").Parser;
    var t = try Terminal.init(gpa, 80, 12, 20);
    defer t.deinit();
    var p: Parser = .{ .gpa = gpa };
    defer p.deinit();

    p.feed(&t,
        "url https://example.com/a/b\r\n" ++
        "file src/core/hints.zig:42:10 and ./run.sh and /etc/hosts\r\n" ++
        "sha c10e394 deadbeef 1234567 abcdefg\r\n" ++
        "ip 192.168.1.42:8080 and 999.1.2.3 and ::1 and fe80::1\r\n" ++
        "uuid 550e8400-e29b-41d4-a716-446655440000\r\n",
    );

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(gpa);
    defer clearHits(gpa, &hits);

    try collect(gpa, &t, 0, 12, .all, &hits);

    const hasKindText = struct {
        fn f(list: []const Hit, kind: Kind, text: []const u8) bool {
            for (list) |h| {
                if (h.kind == kind and std.mem.eql(u8, h.text, text)) return true;
            }
            return false;
        }
    }.f;

    try std.testing.expect(hasKindText(hits.items, .url, "https://example.com/a/b"));
    try std.testing.expect(hasKindText(hits.items, .path, "src/core/hints.zig:42:10"));
    try std.testing.expect(hasKindText(hits.items, .path, "./run.sh"));
    try std.testing.expect(hasKindText(hits.items, .path, "/etc/hosts"));
    try std.testing.expect(hasKindText(hits.items, .git_sha, "c10e394"));
    try std.testing.expect(!hasKindText(hits.items, .git_sha, "1234567"));
    try std.testing.expect(!hasKindText(hits.items, .git_sha, "deadbeef"));
    try std.testing.expect(hasKindText(hits.items, .ip, "192.168.1.42:8080"));
    try std.testing.expect(!hasKindText(hits.items, .ip, "999.1.2.3"));
    try std.testing.expect(hasKindText(hits.items, .ip, "::1"));
    try std.testing.expect(hasKindText(hits.items, .ip, "fe80::1"));
    try std.testing.expect(hasKindText(hits.items, .uuid, "550e8400-e29b-41d4-a716-446655440000"));
}

test "hints support custom regex rules with copy, open, and command actions" {
    const gpa = std.testing.allocator;
    const Parser = @import("parser.zig").Parser;
    var t = try Terminal.init(gpa, 80, 4, 10);
    defer t.deinit();
    var p: Parser = .{ .gpa = gpa };
    defer p.deinit();

    p.feed(&t, "ticket JIRA-420 bug BUG-17 pr PR#99");

    const open_cmd = [_][]const u8{ "my-tool", "{}" };
    const rules = [_]CustomRule{
        .{ .regex = "JIRA-[0-9]+", .action = .copy },
        .{ .regex = "BUG-[0-9]+", .action = .open },
        .{ .regex = "PR#\\d+", .action = .command, .command = &open_cmd },
    };

    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(gpa);
    defer clearHits(gpa, &hits);

    try collectWithOptions(gpa, &t, 0, 4, .all, .{ .rules = &rules }, &hits);
    try std.testing.expectEqual(@as(usize, 3), hits.items.len);
    try std.testing.expectEqual(Kind.custom, hits.items[0].kind);
    try std.testing.expectEqualStrings("JIRA-420", hits.items[0].text);
    try std.testing.expectEqual(RuleAction.copy, hits.items[0].action);
    try std.testing.expectEqualStrings("BUG-17", hits.items[1].text);
    try std.testing.expectEqual(RuleAction.open, hits.items[1].action);
    try std.testing.expectEqualStrings("PR#99", hits.items[2].text);
    try std.testing.expectEqual(RuleAction.command, hits.items[2].action);
    try std.testing.expectEqual(@as(usize, 2), hits.items[2].command.len);
}
