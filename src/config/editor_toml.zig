//! Comment-preserving TOML patcher used by the graphical configuration editor.
const std = @import("std");
const root = @import("root.zig");
const validate = @import("validate.zig");

const Allocator = std.mem.Allocator;

pub const Patch = struct {
    section: []const u8,
    key: []const u8,
    value: []const u8,
    /// Optional sub-table form (e.g. `[font.normal]` instead of `[font] normal = { ... }`).
    /// When a `[<sub_section>]` header exists in the document, it is patched instead.
    sub_section: ?[]const u8 = null,
    sub_key: ?[]const u8 = null,
    sub_value: ?[]const u8 = null,
};

/// Formats a UTF-8 string as a double-quoted TOML basic string.
pub fn formatStringAlloc(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '"' => try out.appendSlice(gpa, "\\\""),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => try out.append(gpa, ch),
        }
    }
    try out.append(gpa, '"');
    return out.toOwnedSlice(gpa);
}

fn parseTableHeader(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len < 3 or trimmed[0] != '[') return null;
    if (trimmed[1] == '[') return null; // skip array-of-tables [[...]]
    const close = std.mem.findScalar(u8, trimmed, ']') orelse return null;
    // Allow trailing comment or whitespace after ']'.
    const after = std.mem.trim(u8, trimmed[close + 1 ..], " \t");
    if (after.len > 0 and after[0] != '#') return null;
    const name = std.mem.trim(u8, trimmed[1..close], " \t");
    return if (name.len > 0) name else null;
}

fn isAnyHeader(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    return trimmed.len >= 3 and trimmed[0] == '[';
}

fn lineKey(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len == 0 or trimmed[0] == '#' or trimmed[0] == '[') return null;
    const eq = std.mem.findScalar(u8, trimmed, '=') orelse return null;
    const key = std.mem.trimEnd(u8, trimmed[0..eq], " \t");
    return if (key.len > 0) key else null;
}

fn hasSection(lines: []const []const u8, section: []const u8) bool {
    for (lines) |l| {
        if (parseTableHeader(l)) |hdr| {
            if (std.mem.eql(u8, hdr, section)) return true;
        }
    }
    return false;
}

fn freeLines(gpa: Allocator, owned: *std.ArrayList([]u8)) void {
    for (owned.items) |s| gpa.free(s);
    owned.deinit(gpa);
}

/// Applies `patches` to `original` while preserving comments, blank lines, and unrelated sections.
pub fn applyPatches(gpa: Allocator, original: []const u8, patches: []const Patch) Allocator.Error![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var owned: std.ArrayList([]u8) = .empty;
    defer freeLines(gpa, &owned);

    if (original.len > 0) {
        var it = std.mem.splitScalar(u8, original, '\n');
        while (it.next()) |raw| {
            const clean = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
            try lines.append(gpa, clean);
        }
        // Drop single trailing empty element produced by trailing newline.
        if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) {
            _ = lines.pop();
        }
    }

    for (patches) |patch| {
        const use_sub = patch.sub_section != null and patch.sub_key != null and patch.sub_value != null and hasSection(lines.items, patch.sub_section.?);
        const sec = if (use_sub) patch.sub_section.? else patch.section;
        const key = if (use_sub) patch.sub_key.? else patch.key;
        const val = if (use_sub) patch.sub_value.? else patch.value;

        const new_line = try std.fmt.allocPrint(gpa, "{s} = {s}", .{ key, val });
        try owned.append(gpa, new_line);

        var sec_start: ?usize = null;
        var sec_end: usize = lines.items.len;
        var key_idx: ?usize = null;
        var in_target = false;

        for (lines.items, 0..) |l, i| {
            if (isAnyHeader(l)) {
                if (in_target) {
                    sec_end = i;
                    break;
                }
                if (parseTableHeader(l)) |hdr| {
                    if (std.mem.eql(u8, hdr, sec)) {
                        in_target = true;
                        sec_start = i;
                    }
                }
                continue;
            }
            if (in_target) {
                if (lineKey(l)) |k| {
                    if (std.mem.eql(u8, k, key)) {
                        key_idx = i;
                        break;
                    }
                }
            }
        }

        if (key_idx) |ki| {
            lines.items[ki] = new_line;
        } else if (sec_start) |ss| {
            // Insert before trailing blank/comment lines belonging to the next section gap.
            var insert_at = sec_end;
            while (insert_at > ss + 1) {
                const prev = std.mem.trim(u8, lines.items[insert_at - 1], " \t");
                if (prev.len == 0) {
                    insert_at -= 1;
                } else {
                    break;
                }
            }
            try lines.insert(gpa, insert_at, new_line);
        } else {
            if (lines.items.len > 0 and std.mem.trim(u8, lines.items[lines.items.len - 1], " \t").len > 0) {
                try lines.append(gpa, "");
            }
            const hdr_line = try std.fmt.allocPrint(gpa, "[{s}]", .{sec});
            try owned.append(gpa, hdr_line);
            try lines.append(gpa, hdr_line);
            try lines.append(gpa, new_line);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (lines.items) |l| {
        try out.appendSlice(gpa, l);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

test "applyPatches preserves comments and validates patched template" {
    const gpa = std.testing.allocator;
    const patches = [_]Patch{
        .{ .section = "window", .key = "opacity", .value = "0.85" },
        .{ .section = "modules.appearance", .key = "opacity", .value = "0.85" },
        .{ .section = "window", .key = "gamma_blending", .value = "true" },
        .{ .section = "modules.renderer", .key = "gamma_blending", .value = "true" },
        .{ .section = "font", .key = "hinting", .value = "\"slight\"" },
        .{ .section = "font", .key = "thickness", .value = "0.50" },
        .{ .section = "font", .key = "contrast", .value = "1.40" },
        .{ .section = "colors", .key = "scheme", .value = "\"tokyo-night\"" },
        .{ .section = "modules.links", .key = "enabled", .value = "false" },
        .{ .section = "cursor", .key = "blink_interval", .value = "500" },
        .{ .section = "modules.mux", .key = "split_gap", .value = "4" },
    };
    const patched = try applyPatches(gpa, root.template_toml, &patches);
    defer gpa.free(patched);

    var rep = try validate.checkTomlString(gpa, "patched.toml", patched);
    defer rep.deinit(gpa);
    if (!rep.ok()) {
        const msg = try rep.formatAlloc(gpa);
        defer gpa.free(msg);
        std.debug.print("patched template invalid:\n{s}", .{msg});
    }
    try std.testing.expect(rep.ok());

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: @import("core").toml.Parser = .{ .arena = arena, .s = patched, .file = "patched.toml" };
    const cfg = try root.fromTomlTest(arena, try parser.parse());
    try std.testing.expectApproxEqAbs(@as(f32, 0.85), cfg.opacity, 0.001);
    try std.testing.expect(cfg.gamma_blending);
    try std.testing.expectEqual(root.FontHinting.slight, cfg.font_hinting);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), cfg.font_thickness, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.4), cfg.font_contrast, 0.001);
    try std.testing.expectEqualStrings("tokyo-night", cfg.color_scheme.?);
    try std.testing.expect(!cfg.modules.links.enabled);
    try std.testing.expectEqual(@as(u32, 500), cfg.blink_interval);
    try std.testing.expectEqual(@as(i32, 4), cfg.modules.mux.split_gap);
    // Comments remain intact
    try std.testing.expect(std.mem.find(u8, patched, "#  zterm —") != null);
}

test "applyPatches on empty input, sub-tables, and invalid value caught by validator" {
    const gpa = std.testing.allocator;

    // Empty input creates clean sections
    const from_empty = try applyPatches(gpa, "", &.{
        .{ .section = "window", .key = "opacity", .value = "0.90" },
        .{ .section = "font", .key = "size", .value = "13.00" },
    });
    defer gpa.free(from_empty);
    var rep_ok = try validate.checkTomlString(gpa, "empty.toml", from_empty);
    defer rep_ok.deinit(gpa);
    try std.testing.expect(rep_ok.ok());

    // Sub-table patching avoids duplicate key/table errors
    const sub_orig =
        \\# keep comment
        \\[font.normal]
        \\family = "Old"
        \\
        \\[profiles.dev]
        \\title = "Dev"
        \\
    ;
    const sub_patched = try applyPatches(gpa, sub_orig, &.{
        .{
            .section = "font",
            .key = "normal",
            .value = "{ family = \"New\" }",
            .sub_section = "font.normal",
            .sub_key = "family",
            .sub_value = "\"New\"",
        },
    });
    defer gpa.free(sub_patched);
    var rep_sub = try validate.checkTomlString(gpa, "sub.toml", sub_patched);
    defer rep_sub.deinit(gpa);
    try std.testing.expect(rep_sub.ok());
    try std.testing.expect(std.mem.find(u8, sub_patched, "family = \"New\"") != null);
    try std.testing.expect(std.mem.find(u8, sub_patched, "# keep comment") != null);
    try std.testing.expect(std.mem.find(u8, sub_patched, "[profiles.dev]") != null);

    // Invalid patched value caught by strict validator
    const bad = try applyPatches(gpa, "", &.{
        .{ .section = "window", .key = "opacity", .value = "9.0" },
    });
    defer gpa.free(bad);
    var rep_bad = try validate.checkTomlString(gpa, "bad.toml", bad);
    defer rep_bad.deinit(gpa);
    try std.testing.expect(!rep_bad.ok());
}
