//! Strict validator for `zterm.toml` / `alacritty.toml` (used by `zterm --check-config`).
const std = @import("std");
const core = @import("core");
const input = @import("input");
const root = @import("root.zig");
const toml = core.toml;

const Allocator = std.mem.Allocator;

pub const Diagnostic = struct {
    file: []u8,
    line: usize,
    message: []u8,
};

pub const Report = struct {
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    pub fn ok(r: *const Report) bool {
        return r.diagnostics.items.len == 0;
    }

    pub fn deinit(r: *Report, gpa: Allocator) void {
        for (r.diagnostics.items) |d| {
            gpa.free(d.file);
            gpa.free(d.message);
        }
        r.diagnostics.deinit(gpa);
    }

    pub fn add(r: *Report, gpa: Allocator, file: []const u8, line: usize, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const msg = try std.fmt.allocPrint(gpa, fmt, args);
        errdefer gpa.free(msg);
        for (r.diagnostics.items) |d| {
            if (d.line == line and std.mem.eql(u8, d.file, file) and std.mem.eql(u8, d.message, msg)) {
                gpa.free(msg);
                return;
            }
        }
        const fdup = try gpa.dupe(u8, file);
        errdefer gpa.free(fdup);
        try r.diagnostics.append(gpa, .{
            .file = fdup,
            .line = if (line == 0) 1 else line,
            .message = msg,
        });
    }

    pub fn formatAlloc(r: *const Report, gpa: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (r.diagnostics.items) |d| {
            const line = try std.fmt.allocPrint(gpa, "{s}:{d}: {s}\n", .{ d.file, d.line, d.message });
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
        }
        return out.toOwnedSlice(gpa);
    }
};

const Ctx = struct {
    gpa: Allocator,
    report: *Report,
    fallback_file: []const u8,

    fn errLoc(ctx: *Ctx, loc: toml.SourceLoc, comptime fmt: []const u8, args: anytype) void {
        const f = if (loc.file.len > 0) loc.file else ctx.fallback_file;
        ctx.report.add(ctx.gpa, f, loc.line, fmt, args) catch {};
    }

    fn errKey(ctx: *Ctx, tbl: *const toml.Table, key: []const u8, comptime fmt: []const u8, args: anytype) void {
        ctx.errLoc(tbl.getLoc(key), fmt, args);
    }

    fn checkUnknown(ctx: *Ctx, tbl: *const toml.Table, section: []const u8, allowed: []const []const u8) void {
        for (tbl.keys()) |k| {
            var known = false;
            for (allowed) |a| {
                if (std.mem.eql(u8, k, a)) {
                    known = true;
                    break;
                }
            }
            if (!known) {
                if (section.len == 0) {
                    ctx.errKey(tbl, k, "unknown section or key '{s}'", .{k});
                } else {
                    ctx.errKey(tbl, k, "unknown key '{s}.{s}'", .{ section, k });
                }
            }
        }
    }

    fn expectTable(ctx: *Ctx, parent: *const toml.Table, key: []const u8, path: []const u8) ?*const toml.Table {
        const v = parent.get(key) orelse return null;
        if (v != .table) {
            ctx.errKey(parent, key, "'{s}' must be a table", .{path});
            return null;
        }
        return v.table;
    }

    fn checkBool(ctx: *Ctx, tbl: *const toml.Table, key: []const u8, path: []const u8) void {
        const v = tbl.get(key) orelse return;
        if (v != .boolean) ctx.errKey(tbl, key, "'{s}' must be a boolean", .{path});
    }

    fn checkString(ctx: *Ctx, tbl: *const toml.Table, key: []const u8, path: []const u8, non_empty: bool) void {
        const v = tbl.get(key) orelse return;
        if (v != .string) {
            ctx.errKey(tbl, key, "'{s}' must be a string", .{path});
            return;
        }
        if (non_empty and v.string.len == 0) {
            ctx.errKey(tbl, key, "'{s}' must not be empty", .{path});
        }
    }

    fn checkStringArray(ctx: *Ctx, tbl: *const toml.Table, key: []const u8, path: []const u8, non_empty_items: bool) void {
        const v = tbl.get(key) orelse return;
        if (v != .array) {
            ctx.errKey(tbl, key, "'{s}' must be an array of strings", .{path});
            return;
        }
        const items = v.array.items.items;
        const locs = v.array.locs.items;
        for (items, 0..) |it, idx| {
            const loc = if (idx < locs.len) locs[idx] else tbl.getLoc(key);
            if (it != .string) {
                ctx.errLoc(loc, "'{s}[{d}]' must be a string", .{ path, idx });
            } else if (non_empty_items and it.string.len == 0) {
                ctx.errLoc(loc, "'{s}[{d}]' must not be empty", .{ path, idx });
            }
        }
    }

    fn checkIntRange(ctx: *Ctx, tbl: *const toml.Table, key: []const u8, path: []const u8, min: i64, max: i64) void {
        const v = tbl.get(key) orelse return;
        if (v != .int) {
            ctx.errKey(tbl, key, "'{s}' must be an integer", .{path});
            return;
        }
        if (v.int < min or v.int > max) {
            ctx.errKey(tbl, key, "'{s}' must be in range {d}..{d} (got {d})", .{ path, min, max, v.int });
        }
    }

    fn checkFloatRange(ctx: *Ctx, tbl: *const toml.Table, key: []const u8, path: []const u8, min: f64, max: f64) void {
        const v = tbl.get(key) orelse return;
        const n: f64 = switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => {
                ctx.errKey(tbl, key, "'{s}' must be a number", .{path});
                return;
            },
        };
        if (std.math.isNan(n) or std.math.isInf(n) or n < min or n > max) {
            ctx.errKey(tbl, key, "'{s}' must be in range {d}..{d} (got {d})", .{ path, min, max, n });
        }
    }

    fn checkEnum(ctx: *Ctx, tbl: *const toml.Table, key: []const u8, path: []const u8, allowed: []const []const u8) void {
        const v = tbl.get(key) orelse return;
        if (v != .string) {
            ctx.errKey(tbl, key, "'{s}' must be a string", .{path});
            return;
        }
        for (allowed) |a| {
            if (std.mem.eql(u8, v.string, a)) return;
        }
        var buf: [256]u8 = undefined;
        var len: usize = 0;
        for (allowed, 0..) |a, idx| {
            if (idx > 0 and len + 2 < buf.len) {
                buf[len] = ',';
                buf[len + 1] = ' ';
                len += 2;
            }
            const n = @min(a.len, buf.len -| len);
            @memcpy(buf[len..][0..n], a[0..n]);
            len += n;
        }
        ctx.errKey(tbl, key, "'{s}' has invalid value '{s}' (expected one of: {s})", .{ path, v.string, buf[0..len] });
    }

    fn checkColor(ctx: *Ctx, tbl: *const toml.Table, key: []const u8, path: []const u8) void {
        const v = tbl.get(key) orelse return;
        if (v != .string) {
            ctx.errKey(tbl, key, "'{s}' must be a color string", .{path});
            return;
        }
        if (root.parseColor(v.string) == null) {
            ctx.errKey(tbl, key, "'{s}' has invalid color '{s}'", .{ path, v.string });
        }
    }

    fn checkCommand(ctx: *Ctx, tbl: *const toml.Table, key: []const u8, path: []const u8) void {
        const v = tbl.get(key) orelse return;
        switch (v) {
            .string => |s| {
                if (s.len == 0) ctx.errKey(tbl, key, "'{s}' must not be empty", .{path});
            },
            .table => |t| {
                ctx.checkUnknown(t, path, &.{ "program", "args" });
                if (t.get("program") == null) {
                    ctx.errKey(tbl, key, "'{s}' table requires 'program'", .{path});
                } else {
                    ctx.checkString(t, "program", "program", true);
                }
                ctx.checkStringArray(t, "args", "args", false);
            },
            else => ctx.errKey(tbl, key, "'{s}' must be a string or table {{ program, args }}", .{path}),
        }
    }

    fn checkFontFace(ctx: *Ctx, parent: *const toml.Table, key: []const u8, path: []const u8, non_empty_family: bool) void {
        const t = ctx.expectTable(parent, key, path) orelse return;
        ctx.checkUnknown(t, path, &.{ "family", "style" });
        ctx.checkString(t, "family", "family", non_empty_family);
        ctx.checkString(t, "style", "style", false);
    }

    fn checkColorSet(ctx: *Ctx, parent: *const toml.Table, key: []const u8, path: []const u8) void {
        const t = ctx.expectTable(parent, key, path) orelse return;
        const names = [_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };
        ctx.checkUnknown(t, path, &names);
        for (names) |n| {
            ctx.checkColor(t, n, n);
        }
    }

    fn checkFgBgTable(ctx: *Ctx, parent: *const toml.Table, key: []const u8, path: []const u8) void {
        const t = ctx.expectTable(parent, key, path) orelse return;
        ctx.checkUnknown(t, path, &.{ "foreground", "background" });
        ctx.checkColor(t, "foreground", "foreground");
        ctx.checkColor(t, "background", "background");
    }

    fn checkPalette(ctx: *Ctx, tbl: *const toml.Table, prefix: []const u8, is_light: bool) void {
        if (is_light) {
            ctx.checkUnknown(tbl, prefix, &.{ "primary", "cursor", "vi_mode_cursor", "selection", "normal", "bright", "dim", "indexed_colors", "search", "tabs", "pane", "palette" });
        } else {
            ctx.checkUnknown(tbl, prefix, &.{ "theme", "scheme", "light_scheme", "light", "draw_bold_text_with_bright_colors", "primary", "cursor", "vi_mode_cursor", "selection", "normal", "bright", "dim", "indexed_colors", "search", "tabs", "pane", "palette" });
            ctx.checkEnum(tbl, "theme", "colors.theme", &.{ "dark", "light", "auto" });
            ctx.checkString(tbl, "scheme", "colors.scheme", true);
            ctx.checkString(tbl, "light_scheme", "colors.light_scheme", true);
            ctx.checkBool(tbl, "draw_bold_text_with_bright_colors", "colors.draw_bold_text_with_bright_colors");
            if (ctx.expectTable(tbl, "light", "colors.light")) |lt| {
                ctx.checkPalette(lt, "colors.light", true);
            }
        }
        ctx.checkFgBgTable(tbl, "primary", "primary");
        if (ctx.expectTable(tbl, "cursor", "cursor")) |ct| {
            ctx.checkUnknown(ct, "cursor", &.{ "cursor", "text" });
            ctx.checkColor(ct, "cursor", "cursor.cursor");
            ctx.checkColor(ct, "text", "cursor.text");
        }
        if (ctx.expectTable(tbl, "vi_mode_cursor", "vi_mode_cursor")) |vt| {
            ctx.checkUnknown(vt, "vi_mode_cursor", &.{ "cursor", "text" });
            ctx.checkColor(vt, "cursor", "vi_mode_cursor.cursor");
            ctx.checkColor(vt, "text", "vi_mode_cursor.text");
        }
        if (ctx.expectTable(tbl, "selection", "selection")) |st| {
            ctx.checkUnknown(st, "selection", &.{ "foreground", "background", "text" });
            ctx.checkColor(st, "foreground", "selection.foreground");
            ctx.checkColor(st, "background", "selection.background");
            ctx.checkColor(st, "text", "selection.text");
        }
        ctx.checkColorSet(tbl, "normal", "normal");
        ctx.checkColorSet(tbl, "bright", "bright");
        ctx.checkColorSet(tbl, "dim", "dim");
        if (tbl.get("indexed_colors")) |iv| {
            if (iv != .array) {
                ctx.errKey(tbl, "indexed_colors", "'indexed_colors' must be an array of tables", .{});
            } else {
                const items = iv.array.items.items;
                const locs = iv.array.locs.items;
                for (items, 0..) |it, idx| {
                    const loc = if (idx < locs.len) locs[idx] else tbl.getLoc("indexed_colors");
                    if (it != .table) {
                        ctx.errLoc(loc, "'indexed_colors[{d}]' must be a table", .{idx});
                        continue;
                    }
                    const et = it.table;
                    ctx.checkUnknown(et, "indexed_colors", &.{ "index", "color" });
                    if (et.get("index") == null) {
                        ctx.errLoc(loc, "'indexed_colors[{d}]' requires 'index'", .{idx});
                    } else {
                        ctx.checkIntRange(et, "index", "indexed_colors.index", 0, 255);
                    }
                    if (et.get("color") == null) {
                        ctx.errLoc(loc, "'indexed_colors[{d}]' requires 'color'", .{idx});
                    } else {
                        ctx.checkColor(et, "color", "indexed_colors.color");
                    }
                }
            }
        }
        if (ctx.expectTable(tbl, "search", "search")) |st| {
            ctx.checkUnknown(st, "search", &.{ "matches", "focused_match" });
            ctx.checkFgBgTable(st, "matches", "search.matches");
            ctx.checkFgBgTable(st, "focused_match", "search.focused_match");
        }
        if (ctx.expectTable(tbl, "tabs", "tabs")) |tt| {
            const keys = [_][]const u8{ "background", "active_background", "active_foreground", "inactive_foreground", "accent", "separator" };
            ctx.checkUnknown(tt, "tabs", &keys);
            for (keys) |k| ctx.checkColor(tt, k, k);
        }
        if (ctx.expectTable(tbl, "pane", "pane")) |pt| {
            ctx.checkUnknown(pt, "pane", &.{ "active_border", "inactive_border" });
            ctx.checkColor(pt, "active_border", "pane.active_border");
            ctx.checkColor(pt, "inactive_border", "pane.inactive_border");
        }
        if (ctx.expectTable(tbl, "palette", "palette")) |pt| {
            const keys = [_][]const u8{ "background", "border", "title", "prompt_background", "foreground", "selected_background", "selected_foreground", "dim_foreground" };
            ctx.checkUnknown(pt, "palette", &keys);
            for (keys) |k| ctx.checkColor(pt, k, k);
        }
    }

    fn checkModules(ctx: *Ctx, mt: *const toml.Table) void {
        const mod_names = [_][]const u8{
            "preset",
            "links",
            "hints",
            "search",
            "vi_mode",
            "command_palette",
            "mux",
            "scrollbar",
            "shell_integration",
            "notifications",
            "paste_guard",
            "graphics",
            "boxdraw",
            "ligatures",
            "color_emoji",
            "primary_selection",
            "fractional_scale",
            "ime",
            "appearance",
            "theme",
            "ipc",
            "font_cache",
            "renderer",
            "kitty_keyboard",
        };
        ctx.checkUnknown(mt, "modules", &mod_names);
        ctx.checkEnum(mt, "preset", "modules.preset", &.{ "full", "minimal" });

        if (ctx.expectTable(mt, "links", "modules.links")) |t| {
            ctx.checkUnknown(t, "modules.links", &.{ "enabled", "direct_click", "ctrl_click", "underline_on_hover", "osc8", "plain_urls" });
            for ([_][]const u8{ "enabled", "direct_click", "ctrl_click", "underline_on_hover", "osc8", "plain_urls" }) |k| ctx.checkBool(t, k, k);
        }
        if (ctx.expectTable(mt, "hints", "modules.hints")) |t| {
            ctx.checkUnknown(t, "modules.hints", &.{ "enabled", "urls", "paths", "git_sha", "ips", "uuids", "alphabet", "rules" });
            for ([_][]const u8{ "enabled", "urls", "paths", "git_sha", "ips", "uuids" }) |k| ctx.checkBool(t, k, k);
            ctx.checkString(t, "alphabet", "modules.hints.alphabet", true);
            if (t.get("rules")) |rv| {
                if (rv != .array) {
                    ctx.errKey(t, "rules", "'modules.hints.rules' must be an array of tables", .{});
                } else {
                    const items = rv.array.items.items;
                    const locs = rv.array.locs.items;
                    for (items, 0..) |it, idx| {
                        const loc = if (idx < locs.len) locs[idx] else t.getLoc("rules");
                        if (it != .table) {
                            ctx.errLoc(loc, "'modules.hints.rules[{d}]' must be a table", .{idx});
                            continue;
                        }
                        const rt = it.table;
                        ctx.checkUnknown(rt, "modules.hints.rules", &.{ "regex", "action", "command" });
                        if (rt.get("regex")) |re_val| {
                            if (re_val != .string) {
                                ctx.errKey(rt, "regex", "'modules.hints.rules.regex' must be a string", .{});
                            } else if (re_val.string.len == 0) {
                                ctx.errKey(rt, "regex", "'modules.hints.rules.regex' must not be empty", .{});
                            } else {
                                _ = core.regex.Regex.compile(re_val.string, true) catch |e| {
                                    ctx.errKey(rt, "regex", "invalid regex '{s}': {s}", .{ re_val.string, @errorName(e) });
                                };
                            }
                        } else {
                            ctx.errLoc(loc, "'modules.hints.rules[{d}]' requires 'regex'", .{idx});
                        }
                        ctx.checkEnum(rt, "action", "modules.hints.rules.action", &.{ "copy", "open", "command" });
                        if (rt.get("action")) |av| {
                            if (av == .string and std.mem.eql(u8, av.string, "command") and rt.get("command") == null) {
                                ctx.errLoc(loc, "'modules.hints.rules[{d}]' with action 'command' requires 'command'", .{idx});
                            }
                        }
                        ctx.checkCommand(rt, "command", "modules.hints.rules.command");
                    }
                }
            }
        }
        if (ctx.expectTable(mt, "search", "modules.search")) |t| {
            ctx.checkUnknown(t, "modules.search", &.{ "enabled", "regex", "smart_case" });
            for ([_][]const u8{ "enabled", "regex", "smart_case" }) |k| ctx.checkBool(t, k, k);
        }
        if (ctx.expectTable(mt, "vi_mode", "modules.vi_mode")) |t| {
            ctx.checkUnknown(t, "modules.vi_mode", &.{"enabled"});
            ctx.checkBool(t, "enabled", "modules.vi_mode.enabled");
        }
        if (ctx.expectTable(mt, "command_palette", "modules.command_palette")) |t| {
            ctx.checkUnknown(t, "modules.command_palette", &.{ "enabled", "max_items" });
            ctx.checkBool(t, "enabled", "modules.command_palette.enabled");
            ctx.checkIntRange(t, "max_items", "modules.command_palette.max_items", 1, 50);
        }
        if (ctx.expectTable(mt, "mux", "modules.mux")) |t| {
            ctx.checkUnknown(t, "modules.mux", &.{ "enabled", "tabs", "splits", "show_tab_bar", "split_gap", "unfocused_split_opacity" });
            for ([_][]const u8{ "enabled", "tabs", "splits" }) |k| ctx.checkBool(t, k, k);
            ctx.checkEnum(t, "show_tab_bar", "modules.mux.show_tab_bar", &.{ "auto", "always", "never" });
            ctx.checkIntRange(t, "split_gap", "modules.mux.split_gap", 0, 24);
            ctx.checkFloatRange(t, "unfocused_split_opacity", "modules.mux.unfocused_split_opacity", 0.2, 1.0);
        }
        if (ctx.expectTable(mt, "scrollbar", "modules.scrollbar")) |t| {
            ctx.checkUnknown(t, "modules.scrollbar", &.{ "enabled", "width", "auto_hide", "min_thumb_px" });
            ctx.checkBool(t, "enabled", "modules.scrollbar.enabled");
            ctx.checkIntRange(t, "width", "modules.scrollbar.width", 2, 24);
            ctx.checkBool(t, "auto_hide", "modules.scrollbar.auto_hide");
            ctx.checkIntRange(t, "min_thumb_px", "modules.scrollbar.min_thumb_px", 8, 120);
        }
        if (ctx.expectTable(mt, "shell_integration", "modules.shell_integration")) |t| {
            ctx.checkUnknown(t, "modules.shell_integration", &.{ "enabled", "prompt_jumps", "copy_last_output", "pipe_pager", "auto_inject" });
            for ([_][]const u8{ "enabled", "prompt_jumps", "copy_last_output", "auto_inject" }) |k| ctx.checkBool(t, k, k);
            ctx.checkString(t, "pipe_pager", "modules.shell_integration.pipe_pager", false);
        }
        if (ctx.expectTable(mt, "notifications", "modules.notifications")) |t| {
            ctx.checkUnknown(t, "modules.notifications", &.{ "enabled", "osc9", "osc99", "osc777", "progress_bar", "long_command_sec", "only_unfocused" });
            for ([_][]const u8{ "enabled", "osc9", "osc99", "osc777", "progress_bar", "only_unfocused" }) |k| ctx.checkBool(t, k, k);
            ctx.checkIntRange(t, "long_command_sec", "modules.notifications.long_command_sec", 0, 3600);
        }
        if (ctx.expectTable(mt, "paste_guard", "modules.paste_guard")) |t| {
            ctx.checkUnknown(t, "modules.paste_guard", &.{ "enabled", "confirm_multiline", "strip_escape" });
            for ([_][]const u8{ "enabled", "confirm_multiline", "strip_escape" }) |k| ctx.checkBool(t, k, k);
        }
        if (ctx.expectTable(mt, "graphics", "modules.graphics")) |t| {
            ctx.checkUnknown(t, "modules.graphics", &.{ "enabled", "kitty", "sixel", "max_memory_mb" });
            for ([_][]const u8{ "enabled", "kitty", "sixel" }) |k| ctx.checkBool(t, k, k);
            ctx.checkIntRange(t, "max_memory_mb", "modules.graphics.max_memory_mb", 1, 1024);
        }
        if (ctx.expectTable(mt, "boxdraw", "modules.boxdraw")) |t| {
            ctx.checkUnknown(t, "modules.boxdraw", &.{ "enabled", "box_drawing", "block_elements", "powerline" });
            for ([_][]const u8{ "enabled", "box_drawing", "block_elements", "powerline" }) |k| ctx.checkBool(t, k, k);
        }
        for ([_][]const u8{ "ligatures", "color_emoji", "fractional_scale", "ime", "kitty_keyboard" }) |name| {
            if (ctx.expectTable(mt, name, name)) |t| {
                ctx.checkUnknown(t, name, &.{"enabled"});
                ctx.checkBool(t, "enabled", "enabled");
            }
        }
        if (ctx.expectTable(mt, "primary_selection", "modules.primary_selection")) |t| {
            ctx.checkUnknown(t, "modules.primary_selection", &.{ "enabled", "copy_on_select", "middle_click_paste" });
            for ([_][]const u8{ "enabled", "copy_on_select", "middle_click_paste" }) |k| ctx.checkBool(t, k, k);
        }
        if (ctx.expectTable(mt, "appearance", "modules.appearance")) |t| {
            ctx.checkUnknown(t, "modules.appearance", &.{ "enabled", "opacity", "opacity_cells", "blur" });
            ctx.checkBool(t, "enabled", "modules.appearance.enabled");
            ctx.checkFloatRange(t, "opacity", "modules.appearance.opacity", 0.0, 1.0);
            ctx.checkBool(t, "opacity_cells", "modules.appearance.opacity_cells");
            ctx.checkBool(t, "blur", "modules.appearance.blur");
        }
        if (ctx.expectTable(mt, "theme", "modules.theme")) |t| {
            ctx.checkUnknown(t, "modules.theme", &.{ "enabled", "mode", "color_scheme_reporting" });
            ctx.checkBool(t, "enabled", "modules.theme.enabled");
            ctx.checkEnum(t, "mode", "modules.theme.mode", &.{ "dark", "light", "auto" });
            ctx.checkBool(t, "color_scheme_reporting", "modules.theme.color_scheme_reporting");
        }
        if (ctx.expectTable(mt, "ipc", "modules.ipc")) |t| {
            ctx.checkUnknown(t, "modules.ipc", &.{ "enabled", "standalone_socket" });
            ctx.checkBool(t, "enabled", "modules.ipc.enabled");
            ctx.checkBool(t, "standalone_socket", "modules.ipc.standalone_socket");
        }
        if (ctx.expectTable(mt, "font_cache", "modules.font_cache")) |t| {
            ctx.checkUnknown(t, "modules.font_cache", &.{ "enabled", "max_idle_fonts", "max_cached_glyphs" });
            ctx.checkBool(t, "enabled", "modules.font_cache.enabled");
            ctx.checkIntRange(t, "max_idle_fonts", "modules.font_cache.max_idle_fonts", 0, 64);
            ctx.checkIntRange(t, "max_cached_glyphs", "modules.font_cache.max_cached_glyphs", 0, 65536);
        }
        if (ctx.expectTable(mt, "renderer", "modules.renderer")) |t| {
            ctx.checkUnknown(t, "modules.renderer", &.{ "enabled", "backend", "row_cache", "gamma_blending", "frame_coalesce_lower_us", "frame_coalesce_upper_us" });
            ctx.checkBool(t, "enabled", "modules.renderer.enabled");
            ctx.checkEnum(t, "backend", "modules.renderer.backend", &.{ "shm", "gpu", "auto", "vulkan", "opengl" });
            ctx.checkBool(t, "row_cache", "modules.renderer.row_cache");
            ctx.checkBool(t, "gamma_blending", "modules.renderer.gamma_blending");
            ctx.checkIntRange(t, "frame_coalesce_lower_us", "modules.renderer.frame_coalesce_lower_us", 0, 100_000);
            ctx.checkIntRange(t, "frame_coalesce_upper_us", "modules.renderer.frame_coalesce_upper_us", 0, 100_000);
        }
    }

    fn checkBindingAction(ctx: *Ctx, bt: *const toml.Table, loc: toml.SourceLoc, path: []const u8, idx: usize) void {
        const has_action = bt.get("action") != null;
        const has_chars = bt.get("chars") != null;
        const has_cmd = bt.get("command") != null;
        const count: u8 = @as(u8, @intFromBool(has_action)) + @as(u8, @intFromBool(has_chars)) + @as(u8, @intFromBool(has_cmd));
        if (count == 0) {
            ctx.errLoc(loc, "'{s}[{d}]' requires one of 'action', 'chars', or 'command'", .{ path, idx });
            return;
        }
        if (count > 1) {
            ctx.errLoc(loc, "'{s}[{d}]' must specify only one of 'action', 'chars', or 'command'", .{ path, idx });
        }
        if (bt.get("action")) |av| {
            if (av != .string) {
                ctx.errKey(bt, "action", "'{s}.action' must be a string", .{path});
            } else if (input.actions.get(av.string) == null) {
                ctx.errKey(bt, "action", "unknown action '{s}'", .{av.string});
            }
        }
        ctx.checkString(bt, "chars", "chars", false);
        ctx.checkCommand(bt, "command", "command");
    }

    fn checkModsAndMode(ctx: *Ctx, bt: *const toml.Table, path: []const u8) void {
        if (bt.get("mods")) |mv| {
            if (mv != .string) {
                ctx.errKey(bt, "mods", "'{s}.mods' must be a string", .{path});
            } else if (input.parseModsStrict(mv.string) == null) {
                ctx.errKey(bt, "mods", "invalid modifier(s) '{s}'", .{mv.string});
            }
        }
        if (bt.get("mode")) |mv| {
            if (mv != .string) {
                ctx.errKey(bt, "mode", "'{s}.mode' must be a string", .{path});
            } else if (input.parseModeFilterStrict(mv.string) == null) {
                ctx.errKey(bt, "mode", "invalid mode filter '{s}'", .{mv.string});
            }
        }
    }

    fn checkBindings(ctx: *Ctx, parent: *const toml.Table, section: []const u8, is_mouse: bool) void {
        const bv = parent.get("bindings") orelse return;
        const path = if (is_mouse) "mouse.bindings" else "keyboard.bindings";
        if (bv != .array) {
            ctx.errKey(parent, "bindings", "'{s}' must be an array of tables", .{path});
            return;
        }
        const items = bv.array.items.items;
        const locs = bv.array.locs.items;
        for (items, 0..) |it, idx| {
            const loc = if (idx < locs.len) locs[idx] else parent.getLoc("bindings");
            if (it != .table) {
                ctx.errLoc(loc, "'{s}[{d}]' must be a table", .{ path, idx });
                continue;
            }
            const bt = it.table;
            if (is_mouse) {
                ctx.checkUnknown(bt, section, &.{ "mouse", "mods", "mode", "action", "chars", "command" });
                if (bt.get("mouse")) |mv| {
                    if (mv != .string) {
                        ctx.errKey(bt, "mouse", "'mouse.bindings.mouse' must be a string", .{});
                    } else if (input.parseMouseButton(mv.string) == null) {
                        ctx.errKey(bt, "mouse", "unknown mouse button '{s}'", .{mv.string});
                    }
                } else {
                    ctx.errLoc(loc, "'{s}[{d}]' requires 'mouse'", .{ path, idx });
                }
            } else {
                ctx.checkUnknown(bt, section, &.{ "key", "mods", "mode", "action", "chars", "command" });
                if (bt.get("key")) |kv| {
                    if (kv != .string) {
                        ctx.errKey(bt, "key", "'keyboard.bindings.key' must be a string", .{});
                    } else if (input.keyFromName(kv.string) == null) {
                        ctx.errKey(bt, "key", "unknown key '{s}'", .{kv.string});
                    }
                } else {
                    ctx.errLoc(loc, "'{s}[{d}]' requires 'key'", .{ path, idx });
                }
            }
            ctx.checkModsAndMode(bt, path);
            ctx.checkBindingAction(bt, loc, path, idx);
        }
    }

    fn checkRoot(ctx: *Ctx, root_tbl: *const toml.Table) void {
        const allowed_root = [_][]const u8{
            "import",
            "shell",
            "general",
            "terminal",
            "paste",
            "env",
            "window",
            "font",
            "scrolling",
            "cursor",
            "selection",
            "bell",
            "notifications",
            "colors",
            "profiles",
            "modules",
            "keyboard",
            "mouse",
        };
        ctx.checkUnknown(root_tbl, "", &allowed_root);
        ctx.checkStringArray(root_tbl, "import", "import", true);
        ctx.checkCommand(root_tbl, "shell", "shell");

        if (ctx.expectTable(root_tbl, "general", "general")) |t| {
            ctx.checkUnknown(t, "general", &.{ "import", "live_config_reload", "working_directory", "save_session", "session_file" });
            ctx.checkStringArray(t, "import", "general.import", true);
            ctx.checkBool(t, "live_config_reload", "general.live_config_reload");
            ctx.checkString(t, "working_directory", "general.working_directory", true);
            ctx.checkBool(t, "save_session", "general.save_session");
            ctx.checkString(t, "session_file", "general.session_file", false);
        }
        if (ctx.expectTable(root_tbl, "terminal", "terminal")) |t| {
            ctx.checkUnknown(t, "terminal", &.{ "shell", "confirm_multiline_paste", "osc52", "term" });
            ctx.checkCommand(t, "shell", "terminal.shell");
            ctx.checkBool(t, "confirm_multiline_paste", "terminal.confirm_multiline_paste");
            ctx.checkEnum(t, "osc52", "terminal.osc52", &.{ "Disabled", "OnlyCopy", "OnlyPaste", "CopyPaste" });
            ctx.checkString(t, "term", "terminal.term", true);
        }
        if (ctx.expectTable(root_tbl, "paste", "paste")) |t| {
            ctx.checkUnknown(t, "paste", &.{"confirm_multiline"});
            ctx.checkBool(t, "confirm_multiline", "paste.confirm_multiline");
        }
        if (ctx.expectTable(root_tbl, "env", "env")) |t| {
            for (t.keys(), t.values()) |k, val| {
                if (val != .string) ctx.errKey(t, k, "'env.{s}' must be a string", .{k});
            }
        }
        if (ctx.expectTable(root_tbl, "window", "window")) |t| {
            ctx.checkUnknown(t, "window", &.{ "dimensions", "padding", "dynamic_padding", "opacity", "opacity_cells", "blur", "renderer", "gamma_blending", "title", "dynamic_title", "startup_mode", "decorations", "class" });
            if (ctx.expectTable(t, "dimensions", "window.dimensions")) |dt| {
                ctx.checkUnknown(dt, "window.dimensions", &.{ "columns", "lines" });
                if (dt.get("columns")) |cv| {
                    if (cv != .int) {
                        ctx.errKey(dt, "columns", "'window.dimensions.columns' must be an integer", .{});
                    } else if (cv.int != 0 and (cv.int < 2 or cv.int > 1000)) {
                        ctx.errKey(dt, "columns", "'window.dimensions.columns' must be 0 or in range 2..1000 (got {d})", .{cv.int});
                    }
                }
                ctx.checkIntRange(dt, "lines", "window.dimensions.lines", 0, 1000);
            }
            if (ctx.expectTable(t, "padding", "window.padding")) |pt| {
                ctx.checkUnknown(pt, "window.padding", &.{ "x", "y" });
                ctx.checkIntRange(pt, "x", "window.padding.x", 0, 500);
                ctx.checkIntRange(pt, "y", "window.padding.y", 0, 500);
            }
            ctx.checkBool(t, "dynamic_padding", "window.dynamic_padding");
            ctx.checkFloatRange(t, "opacity", "window.opacity", 0.0, 1.0);
            ctx.checkBool(t, "opacity_cells", "window.opacity_cells");
            ctx.checkBool(t, "blur", "window.blur");
            ctx.checkEnum(t, "renderer", "window.renderer", &.{ "shm", "gpu", "auto", "vulkan", "opengl" });
            ctx.checkBool(t, "gamma_blending", "window.gamma_blending");
            ctx.checkString(t, "title", "window.title", false);
            ctx.checkBool(t, "dynamic_title", "window.dynamic_title");
            ctx.checkEnum(t, "startup_mode", "window.startup_mode", &.{ "Windowed", "Maximized", "Fullscreen" });
            ctx.checkEnum(t, "decorations", "window.decorations", &.{ "Full", "None" });
            if (ctx.expectTable(t, "class", "window.class")) |ct| {
                ctx.checkUnknown(ct, "window.class", &.{ "instance", "general" });
                ctx.checkString(ct, "instance", "window.class.instance", true);
                ctx.checkString(ct, "general", "window.class.general", true);
            }
        }
        if (ctx.expectTable(root_tbl, "font", "font")) |t| {
            ctx.checkUnknown(t, "font", &.{ "normal", "bold", "italic", "bold_italic", "offset", "glyph_offset", "builtin_box_drawing", "antialias", "hinting", "thickness", "contrast", "size", "ligatures" });
            ctx.checkFontFace(t, "normal", "font.normal", true);
            ctx.checkFontFace(t, "bold", "font.bold", false);
            ctx.checkFontFace(t, "italic", "font.italic", false);
            ctx.checkFontFace(t, "bold_italic", "font.bold_italic", false);
            if (ctx.expectTable(t, "offset", "font.offset")) |ot| {
                ctx.checkUnknown(ot, "font.offset", &.{ "x", "y" });
                ctx.checkIntRange(ot, "x", "font.offset.x", -64, 64);
                ctx.checkIntRange(ot, "y", "font.offset.y", -64, 64);
            }
            if (ctx.expectTable(t, "glyph_offset", "font.glyph_offset")) |got| {
                ctx.checkUnknown(got, "font.glyph_offset", &.{ "x", "y" });
                ctx.checkIntRange(got, "x", "font.glyph_offset.x", -64, 64);
                ctx.checkIntRange(got, "y", "font.glyph_offset.y", -64, 64);
            }
            ctx.checkBool(t, "builtin_box_drawing", "font.builtin_box_drawing");
            ctx.checkEnum(t, "antialias", "font.antialias", &.{ "lcd", "grayscale", "none" });
            ctx.checkEnum(t, "hinting", "font.hinting", &.{ "none", "slight", "medium", "full" });
            ctx.checkFloatRange(t, "thickness", "font.thickness", -1.0, 2.0);
            ctx.checkFloatRange(t, "contrast", "font.contrast", 0.1, 4.0);
            ctx.checkFloatRange(t, "size", "font.size", 1.0, 200.0);
            ctx.checkBool(t, "ligatures", "font.ligatures");
        }
        if (ctx.expectTable(root_tbl, "scrolling", "scrolling")) |t| {
            ctx.checkUnknown(t, "scrolling", &.{ "history", "multiplier" });
            ctx.checkIntRange(t, "history", "scrolling.history", 0, 1_000_000);
            ctx.checkIntRange(t, "multiplier", "scrolling.multiplier", 0, 1000);
        }
        if (ctx.expectTable(root_tbl, "cursor", "cursor")) |t| {
            ctx.checkUnknown(t, "cursor", &.{ "style", "vi_mode_style", "thickness", "blink_interval", "blink_timeout", "unfocused_hollow" });
            if (t.get("style")) |sv| {
                switch (sv) {
                    .string => ctx.checkEnum(t, "style", "cursor.style", &.{ "Block", "Beam", "Underline" }),
                    .table => |st| {
                        ctx.checkUnknown(st, "cursor.style", &.{ "shape", "blinking" });
                        ctx.checkEnum(st, "shape", "cursor.style.shape", &.{ "Block", "Beam", "Underline" });
                        ctx.checkEnum(st, "blinking", "cursor.style.blinking", &.{ "Off", "On", "Always", "Never" });
                    },
                    else => ctx.errKey(t, "style", "'cursor.style' must be a string or table", .{}),
                }
            }
            if (t.get("vi_mode_style")) |vv| {
                switch (vv) {
                    .string => ctx.checkEnum(t, "vi_mode_style", "cursor.vi_mode_style", &.{ "None", "Block", "Beam", "Underline" }),
                    .table => |vt| {
                        ctx.checkUnknown(vt, "cursor.vi_mode_style", &.{ "shape", "blinking" });
                        ctx.checkEnum(vt, "shape", "cursor.vi_mode_style.shape", &.{ "Block", "Beam", "Underline" });
                        ctx.checkEnum(vt, "blinking", "cursor.vi_mode_style.blinking", &.{ "Off", "On", "Always", "Never" });
                    },
                    else => ctx.errKey(t, "vi_mode_style", "'cursor.vi_mode_style' must be a string or table", .{}),
                }
            }
            ctx.checkFloatRange(t, "thickness", "cursor.thickness", 0.01, 1.0);
            ctx.checkIntRange(t, "blink_interval", "cursor.blink_interval", 10, 60_000);
            ctx.checkIntRange(t, "blink_timeout", "cursor.blink_timeout", 0, 3600);
            ctx.checkBool(t, "unfocused_hollow", "cursor.unfocused_hollow");
        }
        if (ctx.expectTable(root_tbl, "selection", "selection")) |t| {
            ctx.checkUnknown(t, "selection", &.{ "save_to_clipboard", "semantic_escape_chars" });
            ctx.checkBool(t, "save_to_clipboard", "selection.save_to_clipboard");
            ctx.checkString(t, "semantic_escape_chars", "selection.semantic_escape_chars", false);
        }
        if (ctx.expectTable(root_tbl, "bell", "bell")) |t| {
            ctx.checkUnknown(t, "bell", &.{ "duration", "color", "command", "notify_threshold_sec" });
            ctx.checkIntRange(t, "duration", "bell.duration", 0, 5000);
            ctx.checkColor(t, "color", "bell.color");
            ctx.checkCommand(t, "command", "bell.command");
            ctx.checkIntRange(t, "notify_threshold_sec", "bell.notify_threshold_sec", 0, 3600);
        }
        if (ctx.expectTable(root_tbl, "notifications", "notifications")) |t| {
            ctx.checkUnknown(t, "notifications", &.{"threshold_sec"});
            ctx.checkIntRange(t, "threshold_sec", "notifications.threshold_sec", 0, 3600);
        }
        if (ctx.expectTable(root_tbl, "colors", "colors")) |t| {
            ctx.checkPalette(t, "colors", false);
        }
        if (ctx.expectTable(root_tbl, "profiles", "profiles")) |pt| {
            for (pt.keys(), pt.values()) |pname, pval| {
                if (pval != .table) {
                    ctx.errKey(pt, pname, "'profiles.{s}' must be a table", .{pname});
                    continue;
                }
                const entry = pval.table;
                ctx.checkUnknown(entry, "profiles", &.{ "shell", "working_directory", "title", "theme", "font", "opacity", "env" });
                ctx.checkCommand(entry, "shell", "shell");
                ctx.checkString(entry, "working_directory", "working_directory", true);
                ctx.checkString(entry, "title", "title", true);
                ctx.checkString(entry, "theme", "theme", true);
                if (ctx.expectTable(entry, "font", "font")) |ft| {
                    ctx.checkUnknown(ft, "font", &.{ "family", "size" });
                    ctx.checkString(ft, "family", "font.family", true);
                    ctx.checkFloatRange(ft, "size", "font.size", 1.0, 200.0);
                }
                ctx.checkFloatRange(entry, "opacity", "opacity", 0.0, 1.0);
                if (ctx.expectTable(entry, "env", "env")) |et| {
                    for (et.keys(), et.values()) |ek, ev| {
                        if (ev != .string) ctx.errKey(et, ek, "'env.{s}' must be a string", .{ek});
                    }
                }
            }
        }
        if (ctx.expectTable(root_tbl, "modules", "modules")) |t| {
            ctx.checkModules(t);
        }
        if (ctx.expectTable(root_tbl, "keyboard", "keyboard")) |t| {
            ctx.checkUnknown(t, "keyboard", &.{"bindings"});
            ctx.checkBindings(t, "keyboard.bindings", false);
        }
        if (ctx.expectTable(root_tbl, "mouse", "mouse")) |t| {
            ctx.checkUnknown(t, "mouse", &.{ "hide_when_typing", "bindings" });
            ctx.checkBool(t, "hide_when_typing", "mouse.hide_when_typing");
            ctx.checkBindings(t, "mouse.bindings", true);
        }
    }
};

fn validateRecursive(
    gpa: Allocator,
    arena: Allocator,
    sys: root.System,
    path: []const u8,
    depth: u8,
    stack: *std.ArrayList([]const u8),
    report: *Report,
    importer_loc: ?toml.SourceLoc,
) Allocator.Error!?toml.Value {
    const text = std.Io.Dir.cwd().readFileAlloc(sys.io, path, arena, .limited(16 << 20)) catch |err| {
        if (err == error.FileNotFound) {
            if (importer_loc) |iloc| {
                const f = if (iloc.file.len > 0) iloc.file else path;
                try report.add(gpa, f, iloc.line, "imported file not found: {s}", .{path});
            } else {
                try report.add(gpa, path, 1, "cannot read file: {t}", .{err});
            }
        } else {
            try report.add(gpa, path, 1, "cannot read file: {t}", .{err});
        }
        return null;
    };

    var p: toml.Parser = .{ .arena = arena, .s = text, .file = path };
    const own = p.parse() catch |err| {
        const reason = switch (err) {
            error.Syntax => "TOML syntax error",
            error.DuplicateKey => "duplicate key",
            error.OutOfMemory => return error.OutOfMemory,
        };
        try report.add(gpa, path, p.line(), "{s}", .{reason});
        return null;
    };

    var ctx: Ctx = .{ .gpa = gpa, .report = report, .fallback_file = path };
    if (own == .table) ctx.checkRoot(own.table);

    const use_general = own.get("general.import") != null;
    const import_path = if (use_general) "general.import" else "import";
    const imports = own.list(import_path);
    const import_locs = own.listLocs(import_path);
    if (imports.len == 0) return own;

    const merged_tbl = try arena.create(toml.Table);
    merged_tbl.* = .empty;
    const merged: toml.Value = .{ .table = merged_tbl };

    try stack.append(gpa, path);
    defer _ = stack.pop();

    for (imports, 0..) |imp, idx| {
        if (imp != .string or imp.string.len == 0) continue;
        const loc = if (idx < import_locs.len) import_locs[idx] else own.locAt(import_path);
        const full = try root.resolveImportPath(arena, sys, path, imp.string);

        var is_cycle = false;
        for (stack.items) |active| {
            if (std.mem.eql(u8, active, full)) {
                is_cycle = true;
                break;
            }
        }
        if (is_cycle) {
            try report.add(gpa, path, loc.line, "cyclic import '{s}'", .{full});
            continue;
        }
        if (depth >= 5) {
            try report.add(gpa, path, loc.line, "import nesting depth exceeds 5 ('{s}')", .{full});
            continue;
        }
        if (try validateRecursive(gpa, arena, sys, full, depth + 1, stack, report, loc)) |sub| {
            try merged.merge(arena, sub);
        }
    }
    try merged.merge(arena, own);
    return merged;
}

/// Validates a configuration file and all its imports without opening a window.
pub fn checkFile(gpa: Allocator, sys: root.System, path: []const u8) Allocator.Error!Report {
    var report: Report = .{};
    errdefer report.deinit(gpa);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(gpa);

    const merged = try validateRecursive(gpa, arena_state.allocator(), sys, path, 0, &stack, &report, null);
    if (merged) |m| {
        if (m == .table) {
            var ctx: Ctx = .{ .gpa = gpa, .report = &report, .fallback_file = path };
            ctx.checkRoot(m.table);
        }
    }
    return report;
}

/// Validates raw TOML text (used by unit tests).
pub fn checkTomlString(gpa: Allocator, file: []const u8, text: []const u8) Allocator.Error!Report {
    var report: Report = .{};
    errdefer report.deinit(gpa);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var p: toml.Parser = .{ .arena = arena_state.allocator(), .s = text, .file = file };
    const own = p.parse() catch |err| {
        const reason = switch (err) {
            error.Syntax => "TOML syntax error",
            error.DuplicateKey => "duplicate key",
            error.OutOfMemory => return error.OutOfMemory,
        };
        try report.add(gpa, file, p.line(), "{s}", .{reason});
        return report;
    };
    if (own == .table) {
        var ctx: Ctx = .{ .gpa = gpa, .report = &report, .fallback_file = file };
        ctx.checkRoot(own.table);
    }
    return report;
}

test "embedded template config passes strict validation" {
    var rep = try checkTomlString(std.testing.allocator, "zterm.example.toml", root.template_toml);
    defer rep.deinit(std.testing.allocator);
    if (!rep.ok()) {
        const s = try rep.formatAlloc(std.testing.allocator);
        defer std.testing.allocator.free(s);
        std.debug.print("template validation failed:\n{s}", .{s});
    }
    try std.testing.expect(rep.ok());
}

test "validator catches unknown keys, bad values, syntax, duplicates, regexes, and bindings" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { text: []const u8, line: usize, substr: []const u8 }{
        .{ .text = "[bogus]\nx = 1\n", .line = 1, .substr = "unknown section or key 'bogus'" },
        .{ .text = "[window]\nopacity = 1.5\n", .line = 2, .substr = "window.opacity" },
        .{ .text = "[window]\nunknown_opt = true\n", .line = 2, .substr = "unknown key 'window.unknown_opt'" },
        .{ .text = "[font]\nantialias = \"subpixel\"\n", .line = 2, .substr = "font.antialias" },
        .{ .text = "[colors.selection]\nforeground = \"notacolor\"\n", .line = 2, .substr = "invalid color" },
        .{ .text = "[colors.light]\nunknown = 1\n", .line = 2, .substr = "colors.light.unknown" },
        .{ .text = "[[modules.hints.rules]]\nregex = \"(abc\"\n", .line = 2, .substr = "invalid regex" },
        .{ .text = "[[modules.hints.rules]]\nregex = \"abc\"\naction = \"command\"\n", .line = 1, .substr = "requires 'command'" },
        .{ .text = "[[keyboard.bindings]]\nkey = \"C\"\nmods = \"Control|Bogus\"\naction = \"Copy\"\n", .line = 3, .substr = "invalid modifier" },
        .{ .text = "[[keyboard.bindings]]\nkey = \"C\"\nmode = \"~Nope\"\naction = \"Copy\"\n", .line = 3, .substr = "invalid mode filter" },
        .{ .text = "[[keyboard.bindings]]\nkey = \"C\"\naction = \"Copy\"\nchars = \"x\"\n", .line = 1, .substr = "only one of" },
        .{ .text = "[[mouse.bindings]]\nmouse = \"Side\"\naction = \"Paste\"\n", .line = 2, .substr = "unknown mouse button" },
        .{ .text = "[window]\nopacity = 0.5\nopacity = 0.8\n", .line = 3, .substr = "duplicate key" },
        .{ .text = "[broken\n", .line = 1, .substr = "TOML syntax error" },
    };
    for (cases) |tc| {
        var rep = try checkTomlString(gpa, "test.toml", tc.text);
        defer rep.deinit(gpa);
        try std.testing.expect(!rep.ok());
        const d = rep.diagnostics.items[0];
        try std.testing.expectEqualStrings("test.toml", d.file);
        try std.testing.expectEqual(tc.line, d.line);
        try std.testing.expect(std.mem.find(u8, d.message, tc.substr) != null);
    }
}

test "checkFile reports missing imports, cyclic imports, and errors inside imported files" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(arena);
    const sys: root.System = .{ .io = std.testing.io, .env = &env };

    const main_path = try std.fmt.allocPrint(arena, "{s}/main.toml", .{base});
    const imp_path = try std.fmt.allocPrint(arena, "{s}/imp.toml", .{base});
    const cyc_a = try std.fmt.allocPrint(arena, "{s}/a.toml", .{base});
    const cyc_b = try std.fmt.allocPrint(arena, "{s}/b.toml", .{base});

    // Missing import
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.toml", .data = "import = [\"missing.toml\"]\n" });
    {
        var rep = try checkFile(gpa, sys, main_path);
        defer rep.deinit(gpa);
        try std.testing.expect(!rep.ok());
        try std.testing.expectEqualStrings(main_path, rep.diagnostics.items[0].file);
        try std.testing.expectEqual(@as(usize, 1), rep.diagnostics.items[0].line);
        try std.testing.expect(std.mem.find(u8, rep.diagnostics.items[0].message, "not found") != null);
    }

    // Error inside imported file reports the imported file and line
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "imp.toml", .data = "[colors]\nprimary = { background = \"#112233\" }\n[window]\nopacity = 2.0\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.toml", .data = "import = [\"imp.toml\"]\n[window]\nopacity = 0.9\n" });
    {
        var rep = try checkFile(gpa, sys, main_path);
        defer rep.deinit(gpa);
        try std.testing.expect(!rep.ok());
        try std.testing.expectEqualStrings(imp_path, rep.diagnostics.items[0].file);
        try std.testing.expectEqual(@as(usize, 4), rep.diagnostics.items[0].line);
    }

        // Cyclic imports
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.toml", .data = "import = [\"b.toml\"]\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.toml", .data = "import = [\"a.toml\"]\n" });
    {
        var rep = try checkFile(gpa, sys, cyc_a);
        defer rep.deinit(gpa);
        try std.testing.expect(!rep.ok());
        try std.testing.expectEqualStrings(cyc_b, rep.diagnostics.items[0].file);
        try std.testing.expect(std.mem.find(u8, rep.diagnostics.items[0].message, "cyclic import") != null);
    }
}

test "validator accepts valid profiles and color schemes and rejects invalid ones" {
    const gpa = std.testing.allocator;
    {
        const ok_toml =
            \\[colors]
            \\scheme = "tokyo-night"
            \\light_scheme = "catppuccin-latte"
            \\[profiles.dev]
            \\shell = { program = "/bin/sh", args = ["-l"] }
            \\working_directory = "~/src"
            \\title = "Dev"
            \\theme = "nord"
            \\opacity = 0.9
            \\[profiles.dev.font]
            \\family = "monospace"
            \\size = 12
            \\[profiles.dev.env]
            \\FOO = "bar"
        ;
        var rep = try checkTomlString(gpa, "ok.toml", ok_toml);
        defer rep.deinit(gpa);
        try std.testing.expect(rep.ok());
    }
    const bad_cases = [_][]const u8{
        "[colors]\nscheme = \"\"\n",
        "[profiles.dev]\nunknown = 1\n",
        "[profiles.dev]\nopacity = 2.0\n",
        "[profiles.dev.font]\nsize = 0\n",
        "[profiles.dev.env]\nNUM = 42\n",
    };
    for (bad_cases) |txt| {
        var rep = try checkTomlString(gpa, "bad.toml", txt);
        defer rep.deinit(gpa);
        try std.testing.expect(!rep.ok());
    }
}

test "validator checks font.hinting, font.thickness, and font.contrast" {
    const gpa = std.testing.allocator;
    {
        var rep = try checkTomlString(gpa, "ok.toml",
            \\[font]
            \\antialias = "grayscale"
            \\hinting = "slight"
            \\thickness = 0.5
            \\contrast = 1.6
        );
        defer rep.deinit(gpa);
        try std.testing.expect(rep.ok());
    }
    const bad = [_]struct { text: []const u8, substr: []const u8 }{
        .{ .text = "[font]\nhinting = \"ultra\"\n", .substr = "font.hinting" },
        .{ .text = "[font]\nthickness = -1.5\n", .substr = "font.thickness" },
        .{ .text = "[font]\nthickness = 2.5\n", .substr = "font.thickness" },
        .{ .text = "[font]\ncontrast = 0.05\n", .substr = "font.contrast" },
        .{ .text = "[font]\ncontrast = 5.0\n", .substr = "font.contrast" },
    };
    for (bad) |tc| {
        var rep = try checkTomlString(gpa, "bad.toml", tc.text);
        defer rep.deinit(gpa);
        try std.testing.expect(!rep.ok());
        try std.testing.expectEqual(@as(usize, 2), rep.diagnostics.items[0].line);
        try std.testing.expect(std.mem.find(u8, rep.diagnostics.items[0].message, tc.substr) != null);
    }
}

test "validator checks remaining alacritty.toml compatibility keys" {
    const gpa = std.testing.allocator;
    {
        var rep = try checkTomlString(gpa, "ok.toml",
            \\[font]
            \\builtin_box_drawing = true
            \\glyph_offset = { x = 1, y = -2 }
            \\[font.normal]
            \\family = "monospace"
            \\style = "Regular"
            \\[window]
            \\decorations = "Full"
            \\class = { instance = "zterm", general = "ZTerm" }
            \\[cursor]
            \\thickness = 0.2
            \\blink_timeout = 5
            \\vi_mode_style = "Block"
            \\[mouse]
            \\hide_when_typing = true
            \\[terminal]
            \\osc52 = "OnlyCopy"
            \\[colors]
            \\draw_bold_text_with_bright_colors = true
            \\[colors.cursor]
            \\text = "#000000"
            \\[colors.vi_mode_cursor]
            \\cursor = "#00ff00"
            \\text = "#111111"
            \\[colors.dim]
            \\red = "#550000"
        );
        defer rep.deinit(gpa);
        try std.testing.expect(rep.ok());
    }
    const bad = [_][]const u8{
        "[window]\ndecorations = \"Minimal\"\n",
        "[window.class]\ninstance = \"\"\n",
        "[cursor]\nthickness = 2.0\n",
        "[cursor]\nvi_mode_style = \"Diamond\"\n",
        "[cursor]\nblink_timeout = 9999\n",
        "[terminal]\nosc52 = \"AllowAll\"\n",
        "[font.glyph_offset]\nx = 99\n",
        "[colors.dim]\norange = \"#ff8800\"\n",
    };
    for (bad) |txt| {
        var rep = try checkTomlString(gpa, "bad.toml", txt);
        defer rep.deinit(gpa);
        try std.testing.expect(!rep.ok());
    }
}

test "fuzz validator checkTomlString on mutated and adversarial configs" {
    const gpa = std.testing.allocator;
    const seed =
        \\[window]
        \\opacity = 0.9
        \\dimensions = { columns = 80, lines = 24 }
        \\padding = { x = 4, y = 4 }
        \\decorations = "Full"
        \\[font]
        \\size = 12.5
        \\antialias = "grayscale"
        \\hinting = "slight"
        \\[font.normal]
        \\family = "monospace"
        \\[colors]
        \\theme = "dark"
        \\scheme = "tokyo-night"
        \\draw_bold_text_with_bright_colors = true
        \\[colors.primary]
        \\foreground = "#c0caf5"
        \\background = "#1a1b26"
        \\[cursor]
        \\style = "Block"
        \\blink = true
        \\thickness = 0.15
        \\[terminal]
        \\osc52 = "OnlyCopy"
        \\[[keyboard.bindings]]
        \\key = "C"
        \\mods = "Control|Shift"
        \\action = "Copy"
        \\[[modules.hints.rules]]
        \\regex = "https?://[^\\s]+"
        \\action = "open"
        \\[profiles.dev]
        \\title = "Dev"
        \\opacity = 0.95
        \\[profiles.dev.env]
        \\TERM = "xterm-256color"
    ;
    const adversarial = [_][]const u8{
        "",
        "import = [\"a\", 123, \"\", true]\n",
        "[colors]\nindexed_colors = [{ index = -1, color = \"#zz\" }, { index = 999 }]\n",
        "[window]\nopacity = nan\ndimensions = { columns = 999999999999, lines = -5 }\n",
        "[[keyboard.bindings]]\nkey = 1\nmods = 2\nmode = \"~~~~\"\naction = 3\nchars = 4\n",
        "[[mouse.bindings]]\nmouse = \"\"\naction = \"Nope\"\n",
        "[[modules.hints.rules]]\nregex = \"((((\"\naction = \"command\"\ncommand = \"\"\n",
        "[profiles]\nfoo = 1\n[profiles.bar]\nshell = { args = [1, \"\"] }\n",
        "[modules.shell_integration]\npipe_pager = []\n",
        "[window.class]\ninstance = \"a\"\ngeneral = 42\n",
    };
    for (adversarial) |adv| {
        var rep = try checkTomlString(gpa, "adv.toml", adv);
        defer rep.deinit(gpa);
        const s = try rep.formatAlloc(gpa);
        gpa.free(s);
    }

    var prng = std.Random.DefaultPrng.init(0xc09f_1970_f022);
    const rng = prng.random();
    const tokens = [_][]const u8{
        "[window]", "[font]", "[colors]", "[cursor]", "[terminal]", "[profiles.x]",
        "[[keyboard.bindings]]", "[[mouse.bindings]]", "[[modules.hints.rules]]",
        "opacity", "size", "family", "scheme", "osc52", "regex", "action", "key",
        "mods", "mode", "import", "true", "false", "0", "-1", "999999", "1.5",
        "\"#112233\"", "\"bad\"", "\"\"", "[]", "{}", "=", "\n", ".", ",",
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..420) |i| {
        buf.clearRetainingCapacity();
        if (i < 220) {
            try buf.appendSlice(gpa, seed);
            const flips = rng.intRangeAtMost(usize, 1, 8);
            for (0..flips) |_| {
                const pos = rng.uintLessThan(usize, buf.items.len);
                const mode = rng.uintLessThan(u8, 3);
                if (mode == 0) {
                    buf.items[pos] = @truncate(rng.intRangeAtMost(u8, 0x20, 0x7e));
                } else if (mode == 1) {
                    buf.items[pos] = rng.int(u8);
                } else {
                    const tok = tokens[rng.uintLessThan(usize, tokens.len)];
                    try buf.append(gpa, '\n');
                    try buf.appendSlice(gpa, tok);
                }
            }
        } else {
            const count = rng.intRangeAtMost(usize, 0, 24);
            for (0..count) |_| {
                const tok = tokens[rng.uintLessThan(usize, tokens.len)];
                try buf.appendSlice(gpa, tok);
                if (rng.boolean()) try buf.append(gpa, ' ');
                if (rng.uintLessThan(u8, 4) == 0) try buf.append(gpa, '\n');
            }
        }
        var rep = try checkTomlString(gpa, "fuzz.toml", buf.items);
        defer rep.deinit(gpa);
        const formatted = try rep.formatAlloc(gpa);
        gpa.free(formatted);
    }
}
