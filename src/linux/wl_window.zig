//! Wayland Window, Pane, rendering lifecycle, and xdg-shell / scale / blur listeners.
const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const appmod = @import("app");
const config = @import("config");
const core = @import("core");
const render = @import("render");
const Pty = @import("pty.zig").Pty;
const fontmod = @import("font.zig");
const Font = fontmod.Font;
const gpu_mod = @import("gpu.zig");
const LinuxGpu = gpu_mod.LinuxGpu;
const DrawImage = gpu_mod.DrawImage;
const server = @import("server.zig");
const wl_clipboard = @import("wl_clipboard.zig");
const wl_util = @import("wl_util.zig");
const wl = @import("wayland.zig");
const WaylandApp = wl.WaylandApp;

const Renderer = render.RendererFor(LinuxGpu, Font);
const mux = appmod.mux;

/// The font settings of a window, for creation, config reload, and scale or size changes.
pub fn fontSpec(cfg: *const config.Config) fontmod.FontSpec {
    return .{
        .normal = cfg.font_family,
        .bold = cfg.font_bold,
        .italic = cfg.font_italic,
        .bold_italic = cfg.font_bold_italic,
        .offset_x = cfg.font_offset_x,
        .offset_y = cfg.font_offset_y,
        .antialias = switch (cfg.font_antialias) {
            .lcd => .lcd,
            .grayscale => .grayscale,
            .none => .none,
        },
        .hinting = switch (cfg.font_hinting) {
            .none => .none,
            .slight => .slight,
            .medium => .medium,
            .full => .full,
        },
        .thickness = cfg.font_thickness,
    };
}

pub const Pane = struct {
    id: mux.PaneId,
    app: *WaylandApp,
    win: ?*Window,
    gpa: std.mem.Allocator,
    state: appmod.State,
    pty: Pty,
    font_family_override: ?[]u8 = null,
    font_size_override: ?f32 = null,
    preview_saved_palette: ?core.palette.Palette = null,
    preview_saved_dark: bool = true,
    rect: mux.Rect = .{ .x = 0, .y = 0, .w = 640, .h = 384 },
    pad_x_eff: i32 = 0,
    pad_y_eff: i32 = 0,
    mutex: std.Io.Mutex = .init,
    reader_thread: ?std.Thread = null,
    pty_closed: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    dirty: std.atomic.Value(bool) = .init(false),
    ui_waiting: std.atomic.Value(bool) = .init(false),
    wake_fd: linux.fd_t,
    stop_fd: linux.fd_t,

    pub fn lock(p: *Pane) void {
        p.ui_waiting.store(true, .release);
        p.mutex.lockUncancelable(std.Options.debug_io);
        p.ui_waiting.store(false, .release);
    }

    pub fn unlock(p: *Pane) void {
        p.mutex.unlock(std.Options.debug_io);
    }

    pub fn readerMain(p: *Pane) void {
        const buf = p.gpa.alloc(u8, 64 << 10) catch return;
        defer p.gpa.free(buf);
        while (p.pty.readOrStop(buf, p.stop_fd, &p.stopping)) |data| {
            if (p.ui_waiting.load(.acquire)) _ = linux.sched_yield();
            p.mutex.lockUncancelable(std.Options.debug_io);
            p.state.feed(data);
            if (p.state.term.reply.items.len > 0) {
                p.pty.write(p.state.term.reply.items);
                p.state.term.reply.clearRetainingCapacity();
            }
            p.mutex.unlock(std.Options.debug_io);
            if (!p.dirty.swap(true, .acq_rel)) {
                const one: u64 = 1;
                _ = linux.write(p.wake_fd, std.mem.asBytes(&one).ptr, 8);
            }
        }
        p.pty_closed.store(true, .release);
        const one: u64 = 1;
        _ = linux.write(p.wake_fd, std.mem.asBytes(&one).ptr, 8);
    }

    pub fn cellAt(p: *const Pane, font: *const Font, phys_x: i32, phys_y: i32) [2]usize {
        return appmod.cellAtPixel(
            phys_x,
            phys_y,
            p.rect.x,
            p.rect.y,
            p.pad_x_eff,
            p.pad_y_eff,
            font.cell_w,
            font.cell_h,
            p.state.term.main.cols,
            p.state.term.main.lines,
        );
    }

    pub fn updateGeom(p: *Pane, r: mux.Rect, font: *const Font) void {
        const win = p.win orelse return;
        p.rect = r;
        const base_x = win.physX(@max(0, p.state.cfg.pad_x));
        const base_y = win.physY(@max(0, p.state.cfg.pad_y));
        const pad_x: u32 = @intCast(base_x * 2);
        const pad_y: u32 = @intCast(base_y * 2);
        const rw: u32 = @intCast(@max(1, r.w));
        const rh: u32 = @intCast(@max(1, r.h));
        const cols = @max(2, (rw -| pad_x) / font.cell_w);
        const lines = @max(1, (rh -| pad_y) / font.cell_h);
        p.lock();
        p.state.term.cell_w = font.cell_w;
        p.state.term.cell_h = font.cell_h;
        p.state.term.win_w = rw;
        p.state.term.win_h = rh;
        p.state.term.graphics.cell_w = font.cell_w;
        p.state.term.graphics.cell_h = font.cell_h;
        const changed = p.state.resize(cols, lines) catch false;
        var reply_buf: [128]u8 = undefined;
        var reply_len: usize = 0;
        if (p.state.term.reply.items.len > 0) {
            reply_len = @min(reply_buf.len, p.state.term.reply.items.len);
            @memcpy(reply_buf[0..reply_len], p.state.term.reply.items[0..reply_len]);
            p.state.term.reply.clearRetainingCapacity();
        }
        const eff = appmod.contentPadding(
            r.w,
            r.h,
            p.state.term.main.cols,
            p.state.term.main.lines,
            font.cell_w,
            font.cell_h,
            base_x,
            base_y,
            p.state.cfg.dynamic_padding,
        );
        p.pad_x_eff = eff[0];
        p.pad_y_eff = eff[1];
        p.unlock();
        if (changed) p.pty.resize(cols, lines);
        if (reply_len > 0) p.pty.write(reply_buf[0..reply_len]);
    }

    pub fn destroy(p: *Pane) i32 {
        wl_util.epollDel(p.app.epfd, p.wake_fd);
        // Signal readerMain to exit FIRST so the last PTY master fd closes cleanly in pty.close().
        p.stopping.store(true, .release);
        const one: u64 = 1;
        _ = linux.write(p.stop_fd, std.mem.asBytes(&one).ptr, 8);
        if (p.reader_thread) |th| th.join();
        const exit_code = p.pty.close();
        _ = linux.close(p.stop_fd);
        _ = linux.close(p.wake_fd);
        if (p.font_family_override) |ff| p.gpa.free(ff);
        p.state.deinit();
        p.gpa.destroy(p);
        return exit_code;
    }
};

pub const DetachedSession = struct {
    name: []u8,
    workspace: mux.Workspace,
    panes: std.ArrayList(*Pane),
    next_pane_id: mux.PaneId,
    cfg: config.Config,
    logical_w: u32,
    logical_h: u32,
    opacity: f32,
    blur: bool,
    runs_command: bool,

    pub fn destroy(ds: *DetachedSession, gpa: std.mem.Allocator) void {
        for (ds.panes.items) |p| _ = p.destroy();
        ds.panes.deinit(gpa);
        ds.workspace.deinit();
        gpa.free(ds.name);
    }
};

pub const EditorSavedPane = struct {
    id: mux.PaneId,
    cfg: config.Config,
    font_size: f32,
    base_colors: core.palette.Palette,
    dark_palette: core.palette.Palette,
    light_palette: core.palette.Palette,
    is_dark: bool,
};

pub const Window = struct {
    app: *WaylandApp,
    gpa: std.mem.Allocator,
    cfg: config.Config,
    font: Font,
    active_font_family: ?[]u8 = null,
    active_font_size: f32 = 0,
    renderer: Renderer,
    surface: *c.wl_surface,
    xdg_surface: *c.xdg_surface,
    toplevel: *c.xdg_toplevel,
    decoration: ?*c.zxdg_toplevel_decoration_v1 = null,
    frac_scale: ?*c.wp_fractional_scale_v1 = null,
    viewport: ?*c.wp_viewport = null,
    bg_effect: ?*c.ext_background_effect_surface_v1 = null,
    frame_cb: ?*c.wl_callback = null,

    workspace: mux.Workspace,
    panes: std.ArrayList(*Pane) = .empty,
    next_pane_id: mux.PaneId = 1,
    draw_images: std.ArrayList(DrawImage) = .empty,
    pane_rects: std.ArrayList(mux.PaneRect) = .empty,
    tab_infos: std.ArrayList(render.TabInfo) = .empty,
    drag_divider: ?mux.DividerHit = null,
    drag_tab: ?usize = null,
    drag_scrollbar_pane: ?mux.PaneId = null,
    broadcast_input: bool = false,
    last_tab_click_idx: ?usize = null,
    last_tab_click_ms: u64 = 0,

    scale_120: u32 = 120,
    logical_w: u32 = 640,
    logical_h: u32 = 384,
    opacity: f32 = 1.0,
    blur: bool = false,

    dirty: std.atomic.Value(bool) = .init(true),
    timer_lower: linux.fd_t,
    timer_upper: linux.fd_t,
    blink_fd: linux.fd_t,
    blink_paused: bool = false,
    last_activity_ms: u64 = 0,
    timer_upper_armed: bool = false,

    configured: bool = false,
    pending_w: u32 = 0,
    pending_h: u32 = 0,
    first_commit_done: bool = false,
    should_close: bool = false,
    should_detach: bool = false,
    fullscreen: bool = false,
    maximized: bool = false,

    /// Named persistent session metadata (used in `--server` mode).
    session_name: ?[]u8 = null,
    client_fd: linux.fd_t = -1,
    last_exit_code: i32 = 0,

    /// Opened to run a given command, so it does not take part in session autosave.
    runs_command: bool = false,

    // Visual bell flash
    bell_until_ms: u64 = 0,

    // Graphical config editor pre-edit snapshot & owned string mirrors
    editor_saved_cfg: ?config.Config = null,
    editor_saved_opacity: f32 = 1.0,
    editor_saved_blur: bool = false,
    editor_saved_font_size: f32 = 11.25,
    editor_saved_panes: std.ArrayList(EditorSavedPane) = .empty,
    editor_owned_font_family: ?[]u8 = null,
    editor_owned_title: ?[]u8 = null,

    // Key-to-screen latency measurement
    pending_key_ns: u64 = 0,
    pty_dirty_seen: bool = false,
    latency_samples: [1024]u64 = @splat(0),
    latency_count: usize = 0,
    latency_head: usize = 0,

    // Startup timing instrumentation (`ZTERM_STARTUP_LOG`)
    child_spawn_ns: u64 = 0,
    first_frame_logged: bool = false,

    fn logFirstFrame(w: *Window) void {
        if (w.first_frame_logged) return;
        w.first_frame_logged = true;
        const target = w.app.opts.startup_log orelse return;
        if (target.len == 0) return;
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "startup first_frame_ns={d} child_spawn_ns={d}\n", .{ wl_util.nowNs(), w.child_spawn_ns }) catch return;
        if (std.mem.eql(u8, target, "1")) {
            server.writeAll(2, line) catch {};
        } else if (target[0] == '/') {
            var path_buf: [4096]u8 = undefined;
            const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{target}, 0) catch return;
            const rc = linux.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o644);
            if (linux.errno(rc) != .SUCCESS) return;
            const fd: linux.fd_t = @intCast(rc);
            defer _ = linux.close(fd);
            server.writeAll(fd, line) catch {};
        }
    }

    pub fn noteActivity(w: *Window) void {
        w.last_activity_ms = wl_util.nowMs();
        if (w.blink_paused) {
            w.blink_paused = false;
            if (w.panes.items.len > 0) {
                const p = w.activePane();
                p.lock();
                p.state.cursor_on = true;
                p.unlock();
            }
            if (w.cfg.cursor.blink) {
                const iv = @as(u64, w.cfg.blink_interval) * 1_000_000;
                wl_util.setTimerNs(w.blink_fd, iv, iv);
            }
            w.scheduleRender();
        }
    }

    pub fn markKeySent(w: *Window) void {
        if (w.pending_key_ns == 0) w.pending_key_ns = wl_util.nowNs();
    }

    pub fn recordLatency(w: *Window) void {
        if (w.pending_key_ns == 0) return;
        const delta_us = (wl_util.nowNs() -| w.pending_key_ns) / 1000;
        w.pending_key_ns = 0;
        w.latency_samples[w.latency_head] = delta_us;
        w.latency_head = (w.latency_head + 1) % w.latency_samples.len;
        if (w.latency_count < w.latency_samples.len) w.latency_count += 1;
        if (w.app.opts.log_latency) {
            std.debug.print("zterm-latency: {d} us\n", .{delta_us});
        }
    }

    pub fn formatLatencyStats(w: *const Window, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (w.latency_count == 0) {
            try out.appendSlice(gpa, "no samples yet\n");
            return;
        }
        var sorted: [1024]u64 = undefined;
        const n = w.latency_count;
        @memcpy(sorted[0..n], w.latency_samples[0..n]);
        std.mem.sort(u64, sorted[0..n], {}, std.sort.asc(u64));
        const pct = struct {
            fn f(arr: []const u64, p: usize) u64 {
                const idx = ((arr.len - 1) * p) / 100;
                return arr[idx];
            }
        }.f;
        const line = try std.fmt.allocPrint(gpa, "count={d} min={d}us p50={d}us p95={d}us p99={d}us max={d}us\n", .{
            n, sorted[0], pct(sorted[0..n], 50), pct(sorted[0..n], 95), pct(sorted[0..n], 99), sorted[n - 1],
        });
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
    }

    pub fn findPane(w: *Window, id: mux.PaneId) ?*Pane {
        for (w.panes.items) |p| if (p.id == id) return p;
        return null;
    }

    pub fn activePane(w: *Window) *Pane {
        return w.findPane(w.workspace.activePane()) orelse w.panes.items[0];
    }

    pub fn paneAt(w: *Window, px: i32, py: i32) ?*Pane {
        for (w.pane_rects.items) |pr| {
            const r = pr.rect;
            if (px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h) {
                return w.findPane(pr.id);
            }
        }
        return null;
    }

    pub fn tabBarH(w: *const Window) i32 {
        return switch (w.cfg.modules.mux.show_tab_bar) {
            .never => 0,
            .always, .auto => @intCast(w.font.cell_h + 6),
        };
    }

    pub fn splitGap(w: *const Window) i32 {
        return @max(0, w.cfg.modules.mux.split_gap);
    }

    pub fn effectiveScale120(w: *const Window) u32 {
        return if (w.cfg.modules.fractional_scale.enabled) w.scale_120 else 120;
    }

    pub fn physX(w: *const Window, lx: i32) i32 {
        const s = w.effectiveScale120();
        return @intCast(@divTrunc(@as(i64, lx) * s + 60, 120));
    }

    pub fn physY(w: *const Window, ly: i32) i32 {
        const s = w.effectiveScale120();
        return @intCast(@divTrunc(@as(i64, ly) * s + 60, 120));
    }

    pub fn physFixed(w: *const Window, fixed: c.wl_fixed_t) i32 {
        return appmod.fixedToPhys(fixed, w.effectiveScale120());
    }

    pub fn physSize(w: *const Window, lw: u32, lh: u32) [2]u32 {
        const s = w.effectiveScale120();
        const pw = @max(1, @as(u32, @intCast((@as(u64, lw) * s + 60) / 120)));
        const ph = @max(1, @as(u32, @intCast((@as(u64, lh) * s + 60) / 120)));
        return .{ pw, ph };
    }

    fn fileExists(gpa: std.mem.Allocator, path: []const u8) bool {
        const pz = gpa.dupeSentinel(u8, path, 0) catch return false;
        defer gpa.free(pz);
        const rc = linux.faccessat(linux.AT.FDCWD, pz.ptr, linux.R_OK, 0);
        return linux.errno(rc) == .SUCCESS;
    }

    fn findShellIntegrationDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]u8 {
        if (env.get("ZTERM_RESOURCES_DIR")) |rd| if (rd.len > 0) {
            const p = std.fmt.allocPrint(gpa, "{s}/shell-integration", .{rd}) catch return null;
            const probe = std.fmt.allocPrint(gpa, "{s}/zterm.bash", .{p}) catch {
                gpa.free(p);
                return null;
            };
            defer gpa.free(probe);
            if (fileExists(gpa, probe)) return p;
            gpa.free(p);
        };
        const fixed = [_][]const u8{
            "/usr/share/zterm/shell-integration",
            "/usr/local/share/zterm/shell-integration",
        };
        for (fixed) |dir| {
            const probe = std.fmt.allocPrint(gpa, "{s}/zterm.bash", .{dir}) catch continue;
            defer gpa.free(probe);
            if (fileExists(gpa, probe)) return gpa.dupe(u8, dir) catch null;
        }
        if (env.get("HOME")) |home| if (home.len > 0) {
            const p = std.fmt.allocPrint(gpa, "{s}/.local/share/zterm/shell-integration", .{home}) catch return null;
            const probe = std.fmt.allocPrint(gpa, "{s}/zterm.bash", .{p}) catch {
                gpa.free(p);
                return null;
            };
            defer gpa.free(probe);
            if (fileExists(gpa, probe)) return p;
            gpa.free(p);
        };
        var exe_buf: [4096]u8 = undefined;
        const rc = linux.readlink("/proc/self/exe", &exe_buf, exe_buf.len);
        if (linux.errno(rc) == .SUCCESS and rc > 0) {
            const exe = exe_buf[0..rc];
            if (std.fs.path.dirname(exe)) |bin_dir| {
                const cand = std.fmt.allocPrint(gpa, "{s}/../../extra/shell-integration", .{bin_dir}) catch return null;
                const probe = std.fmt.allocPrint(gpa, "{s}/zterm.bash", .{cand}) catch {
                    gpa.free(cand);
                    return null;
                };
                defer gpa.free(probe);
                if (fileExists(gpa, probe)) return cand;
                gpa.free(cand);
            }
        }
        return null;
    }

    pub fn spawnStandalonePty(
        gpa: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        socket_path: ?[]const u8,
        cfg_env: []const [2][]const u8,
        prof_env: []const [2][]const u8,
        term_name: []const u8,
        auto_inject_shell: bool,
        argv: []const []const u8,
        cwd: ?[]const u8,
        cols: usize,
        lines: usize,
    ) !Pty {
        var extra: std.ArrayList([2][]const u8) = .empty;
        defer extra.deinit(gpa);
        var owned_strs: std.ArrayList([]u8) = .empty;
        defer {
            for (owned_strs.items) |s| gpa.free(s);
            owned_strs.deinit(gpa);
        }
        var mod_argv: std.ArrayList([]const u8) = .empty;
        defer mod_argv.deinit(gpa);

        try extra.append(gpa, .{ "TERM", if (term_name.len > 0) term_name else "xterm-256color" });
        try extra.append(gpa, .{ "COLORTERM", "truecolor" });
        try extra.append(gpa, .{ "TERM_PROGRAM", "zterm" });
        if (socket_path) |sp| try extra.append(gpa, .{ "ZTERM_LISTEN_SOCKET", sp });

        var effective_argv = argv;
        if (auto_inject_shell and argv.len == 1) {
            if (findShellIntegrationDir(gpa, env)) |si_dir| {
                defer gpa.free(si_dir);
                const base = std.fs.path.basename(argv[0]);
                if (std.mem.eql(u8, base, "bash")) {
                    const script = try std.fmt.allocPrint(gpa, "{s}/zterm.bash", .{si_dir});
                    try owned_strs.append(gpa, script);
                    try extra.append(gpa, .{ "ZTERM_SHELL_INTEGRATION", "1" });
                    try extra.append(gpa, .{ "ZTERM_BASH_INJECT", "1" });
                    try mod_argv.appendSlice(gpa, &.{ argv[0], "--init-file", script });
                    effective_argv = mod_argv.items;
                } else if (std.mem.eql(u8, base, "zsh")) {
                    const zdot = try std.fmt.allocPrint(gpa, "{s}/zsh", .{si_dir});
                    const script = try std.fmt.allocPrint(gpa, "{s}/zterm.zsh", .{si_dir});
                    try owned_strs.append(gpa, zdot);
                    try owned_strs.append(gpa, script);
                    try extra.append(gpa, .{ "ZTERM_SHELL_INTEGRATION", "1" });
                    try extra.append(gpa, .{ "ZTERM_SHELL_INTEGRATION_SCRIPT", script });
                    if (env.get("ZDOTDIR")) |orig_zd| {
                        try extra.append(gpa, .{ "ZTERM_ORIG_ZDOTDIR", orig_zd });
                    }
                    try extra.append(gpa, .{ "ZDOTDIR", zdot });
                } else if (std.mem.eql(u8, base, "fish")) {
                    const init_cmd = try std.fmt.allocPrint(gpa, "source '{s}/zterm.fish'", .{si_dir});
                    try owned_strs.append(gpa, init_cmd);
                    try extra.append(gpa, .{ "ZTERM_SHELL_INTEGRATION", "1" });
                    try mod_argv.appendSlice(gpa, &.{ argv[0], "--init-command", init_cmd });
                    effective_argv = mod_argv.items;
                }
            }
        }

        for (cfg_env) |e| try extra.append(gpa, e);
        for (prof_env) |e| try extra.append(gpa, e);
        return Pty.spawnWithEnv(gpa, env, extra.items, effective_argv, cwd, cols, lines);
    }

    pub fn spawnPane(w: *Window, argv: []const []const u8, cwd: ?[]const u8, raw_env: ?[]const []const u8, cols: usize, lines: usize) !*Pane {
        return w.spawnPaneInternal(argv, cwd, raw_env, &.{}, cols, lines, null);
    }

    pub fn spawnPaneWithProfileEnv(w: *Window, argv: []const []const u8, cwd: ?[]const u8, raw_env: ?[]const []const u8, prof_env: []const [2][]const u8, cols: usize, lines: usize) !*Pane {
        return w.spawnPaneInternal(argv, cwd, raw_env, prof_env, cols, lines, null);
    }

    pub fn spawnPaneInternal(w: *Window, argv: []const []const u8, cwd: ?[]const u8, raw_env: ?[]const []const u8, prof_env: []const [2][]const u8, cols: usize, lines: usize, pre_pty: ?Pty) !*Pane {
        var pcfg = w.cfg;
        pcfg.cols = cols;
        pcfg.lines = lines;
        if (w.child_spawn_ns == 0) w.child_spawn_ns = wl_util.nowNs();

        var pty = if (pre_pty) |pp|
            pp
        else if (raw_env) |re| blk: {
            if (prof_env.len == 0) break :blk try Pty.spawnRawEnv(w.gpa, re, argv, cwd, cols, lines);
            var merged: std.ArrayList([]const u8) = .empty;
            defer merged.deinit(w.gpa);
            var owned: std.ArrayList([]u8) = .empty;
            defer {
                for (owned.items) |s| w.gpa.free(s);
                owned.deinit(w.gpa);
            }
            for (re) |kv| {
                const eq = std.mem.findScalar(u8, kv, '=');
                const key = if (eq) |idx| kv[0..idx] else kv;
                var overridden = false;
                for (prof_env) |pe| {
                    if (std.mem.eql(u8, key, pe[0])) {
                        overridden = true;
                        break;
                    }
                }
                if (!overridden) try merged.append(w.gpa, kv);
            }
            for (prof_env) |pe| {
                const kv = try std.fmt.allocPrint(w.gpa, "{s}={s}", .{ pe[0], pe[1] });
                try owned.append(w.gpa, kv);
                try merged.append(w.gpa, kv);
            }
            break :blk try Pty.spawnRawEnv(w.gpa, merged.items, argv, cwd, cols, lines);
        } else try Window.spawnStandalonePty(
            w.gpa,
            w.app.env,
            w.app.socket_path,
            pcfg.env,
            prof_env,
            pcfg.term,
            pcfg.modules.shell_integration.enabled and pcfg.modules.shell_integration.auto_inject,
            argv,
            cwd,
            cols,
            lines,
        );
        errdefer _ = pty.close();

        var state = try appmod.State.init(w.gpa, pcfg);
        state.term.cell_w = w.font.cell_w;
        state.term.cell_h = w.font.cell_h;
        state.term.graphics.cell_w = w.font.cell_w;
        state.term.graphics.cell_h = w.font.cell_h;
        state.term.graphics.file_loader = wl_util.kittyFileLoader;

        const pid = w.next_pane_id;
        w.next_pane_id += 1;
        const p = try w.gpa.create(Pane);
        p.* = .{
            .id = pid,
            .app = w.app,
            .win = w,
            .gpa = w.gpa,
            .state = state,
            .pty = pty,
            .wake_fd = try wl_util.createEventFd(),
            .stop_fd = try wl_util.createEventFd(),
        };
        wl_util.epollAdd(w.app.epfd, p.wake_fd);
        p.reader_thread = try std.Thread.spawn(.{}, Pane.readerMain, .{p});
        try w.panes.append(w.gpa, p);
        return p;
    }

    pub fn relayout(w: *Window) void {
        const gw: i32 = @intCast(w.renderer.gpu.getWidth());
        const gh: i32 = @intCast(w.renderer.gpu.getHeight());
        const vp: mux.Rect = .{ .x = 0, .y = 0, .w = gw, .h = gh };
        w.workspace.layout(vp, w.tabBarH(), w.splitGap(), &w.pane_rects) catch return;
        for (w.pane_rects.items) |pr| {
            if (w.findPane(pr.id)) |p| p.updateGeom(pr.rect, &w.font);
        }
        w.renderer.cache_valid = false;
        w.scheduleRender();
    }

    pub fn updateSurfaceOpacity(w: *Window) void {
        const eff_op = if (w.cfg.modules.appearance.enabled) w.opacity else 1.0;
        w.renderer.gpu.setOpacity(eff_op, w.cfg.modules.appearance.opacity_cells);
        if (eff_op >= 0.999) {
            if (c.wl_compositor_create_region(w.app.compositor.?)) |reg| {
                c.wl_region_add(reg, 0, 0, @intCast(w.logical_w), @intCast(w.logical_h));
                c.wl_surface_set_opaque_region(w.surface, reg);
                c.wl_region_destroy(reg);
            }
            if (w.bg_effect) |be| c.ext_background_effect_surface_v1_set_blur_region(be, null);
        } else {
            c.wl_surface_set_opaque_region(w.surface, null);
            if (w.blur and w.app.blur_supported) {
                if (w.bg_effect == null) if (w.app.bg_effect_mgr) |mgr| {
                    w.bg_effect = c.ext_background_effect_manager_v1_get_background_effect(mgr, w.surface);
                };
                if (w.bg_effect) |be| {
                    if (c.wl_compositor_create_region(w.app.compositor.?)) |reg| {
                        c.wl_region_add(reg, 0, 0, @intCast(w.logical_w), @intCast(w.logical_h));
                        c.ext_background_effect_surface_v1_set_blur_region(be, reg);
                        c.wl_region_destroy(reg);
                    }
                }
            } else if (w.bg_effect) |be| {
                c.ext_background_effect_surface_v1_set_blur_region(be, null);
            }
        }
    }

    pub fn scheduleRender(w: *Window) void {
        w.dirty.store(true, .release);
        if (w.frame_cb != null) return;
        const lo: u64 = @as(u64, w.cfg.modules.renderer.frame_coalesce_lower_us) * 1000;
        const hi: u64 = @as(u64, w.cfg.modules.renderer.frame_coalesce_upper_us) * 1000;
        wl_util.setTimerNs(w.timer_lower, @max(1000, lo), 0);
        if (!w.timer_upper_armed) {
            w.timer_upper_armed = true;
            wl_util.setTimerNs(w.timer_upper, @max(1000, hi), 0);
        }
    }

    fn collectPaneImages(w: *Window, p: *Pane, rect: mux.Rect, offset: usize) void {
        const g = p.state.term.screen();
        if (p.state.term.graphics.placements.items.len == 0) return;
        const first = g.history() - @min(offset, g.history());
        const first_id = g.evicted + first;
        const last_id = first_id + g.lines;
        const cw: i32 = @intCast(w.font.cell_w);
        const ch: i32 = @intCast(w.font.cell_h);
        for (p.state.term.graphics.placements.items) |pl| {
            if (pl.row_id + pl.rows <= first_id or pl.row_id >= last_id) continue;
            const img = p.state.term.graphics.images.getPtr(pl.image_id) orelse continue;
            const row_off: i32 = @intCast(@as(i64, @intCast(pl.row_id)) - @as(i64, @intCast(first_id)));
            const raw_im: DrawImage = .{
                .id = img.id ^ (@as(u32, p.id) << 24),
                .gen = img.gen,
                .dst_x = rect.x + p.pad_x_eff + @as(i32, @intCast(pl.col)) * cw,
                .dst_y = rect.y + p.pad_y_eff + row_off * ch,
                .dst_w = @as(i32, @intCast(pl.cols)) * cw,
                .dst_h = @as(i32, @intCast(pl.rows)) * ch,
                .src_x = pl.src_x,
                .src_y = pl.src_y,
                .src_w = pl.src_w,
                .src_h = pl.src_h,
                .img_w = img.width,
                .img_h = img.height,
                .rgba = img.rgba,
                .z_index = pl.z_index,
            };
            if (render.clipDrawImage(raw_im, rect.x, rect.y, rect.w, rect.h)) |clipped| {
                w.draw_images.append(w.gpa, clipped) catch return;
            }
        }
    }

    fn handlePaneEvents(w: *Window, p: *Pane, is_active: bool) void {
        const ev = p.state.term.events;
        p.state.term.events = .{};
        if (is_active and ev.title and p.state.cfg.dynamic_title) {
            if (w.gpa.dupeSentinel(u8, p.state.term.title.items, 0) catch null) |tz| {
                defer w.gpa.free(tz);
                c.xdg_toplevel_set_title(w.toplevel, tz.ptr);
            }
        }
        if (ev.clipboard_set) w.app.setClipboard(p.state.term.clipboard.items);
        if (ev.clipboard_get) {
            if (wl_clipboard.readClipboard(w.app)) |txt| {
                defer w.gpa.free(txt);
                if (appmod.State.formatOsc52Reply(w.gpa, txt)) |reply| {
                    defer w.gpa.free(reply);
                    p.pty.write(reply);
                } else |_| {}
            } else {
                if (appmod.State.formatOsc52Reply(w.gpa, "")) |reply| {
                    defer w.gpa.free(reply);
                    p.pty.write(reply);
                } else |_| {}
            }
        }
        if (ev.bell) {
            if (w.cfg.bell_duration_ms > 0) {
                w.bell_until_ms = wl_util.nowMs() + w.cfg.bell_duration_ms;
            }
            if (w.cfg.bell_command.len > 0) {
                wl_util.spawnDetached(w.gpa, w.app.env, w.cfg.bell_command[0], w.cfg.bell_command);
            }
        }
        if (ev.notification and w.cfg.modules.notifications.enabled) {
            const is_focused = w.app.focused_win == w and p.state.focused;
            if (!w.cfg.modules.notifications.only_unfocused or !is_focused) {
                w.app.sendNotification(p.state.term.notification.title.items, p.state.term.notification.body.items, p.state.term.notification.urgency);
            }
        }
        if (ev.cmd_started or ev.cmd_finished) {
            if (p.state.pollCommandTiming(wl_util.nowMs(), ev.cmd_started, ev.cmd_finished)) |msg| {
                w.app.sendNotification(msg[0], msg[1], 1);
            }
        }
    }

    pub fn renderNow(w: *Window) void {
        if (!w.configured or w.frame_cb != null) return;
        wl_util.disarmTimer(w.timer_lower);
        wl_util.disarmTimer(w.timer_upper);
        w.timer_upper_armed = false;
        w.dirty.store(false, .release);

        const gw: i32 = @intCast(w.renderer.gpu.getWidth());
        const gh: i32 = @intCast(w.renderer.gpu.getHeight());
        const vp: mux.Rect = .{ .x = 0, .y = 0, .w = gw, .h = gh };
        w.workspace.layout(vp, w.tabBarH(), w.splitGap(), &w.pane_rects) catch return;
        if (w.pane_rects.items.len == 0) return;

        w.draw_images.clearRetainingCapacity();
        const preedit: ?[]const u8 = if (w.cfg.modules.ime.enabled and w.app.ime_preedit.items.len > 0) w.app.ime_preedit.items else null;
        const show_bar = w.workspace.tabBarVisible(w.tabBarH());
        const single = !show_bar and w.pane_rects.items.len == 1;
        var bg = w.cfg.colors.bg;
        var active_colors = w.cfg.colors;

        if (single) {
            const p = w.findPane(w.pane_rects.items[0].id) orelse return;
            p.lock();
            if (p.dirty.swap(false, .acq_rel)) w.pty_dirty_seen = true;
            if (p.state.syncWait(wl_util.nowMs())) {
                p.dirty.store(true, .release);
                p.unlock();
                wl_util.setTimerNs(w.timer_lower, 2_000_000, 0);
                return;
            }
            w.handlePaneEvents(p, true);
            bg = p.state.term.colors.bg;
            var fr = p.state.frame(p.rect.x + p.pad_x_eff, p.rect.y + p.pad_y_eff);
            fr.preedit = preedit;
            const built = w.renderer.build(&p.state.term, &w.font, fr);
            w.collectPaneImages(p, w.pane_rects.items[0].rect, fr.offset);
            // Update IME cursor rect
            if (w.app.focused_win == w) if (w.app.text_input) |ti| {
                const eff_s: i32 = @intCast(w.effectiveScale120());
                const cx = @divTrunc((p.rect.x + p.pad_x_eff + @as(i32, @intCast(p.state.term.cur.pos.x * w.font.cell_w))) * 120, eff_s);
                const cy = @divTrunc((p.rect.y + p.pad_y_eff + @as(i32, @intCast(p.state.term.cur.pos.y * w.font.cell_h))) * 120, eff_s);
                c.zwp_text_input_v3_set_cursor_rectangle(ti, cx, cy, @intCast(w.font.cell_w), @intCast(w.font.cell_h));
                c.zwp_text_input_v3_commit(ti);
            };
            p.unlock();
            built catch return;
        } else {
            w.renderer.beginMulti();
            const multi_pane = w.pane_rects.items.len > 1;
            for (w.pane_rects.items) |pr| {
                const p = w.findPane(pr.id) orelse continue;
                p.lock();
                if (p.dirty.swap(false, .acq_rel)) w.pty_dirty_seen = true;
                w.handlePaneEvents(p, pr.focused);
                if (pr.focused) {
                    bg = p.state.term.colors.bg;
                    active_colors = p.state.term.colors;
                }
                var fr = p.state.frame(pr.rect.x + p.pad_x_eff, pr.rect.y + p.pad_y_eff);
                fr.focused = fr.focused and pr.focused;
                fr.dim_opacity = if (multi_pane and !pr.focused) w.cfg.modules.mux.unfocused_split_opacity else 1.0;
                if (pr.focused) fr.preedit = preedit;
                w.renderer.addPane(&p.state.term, &w.font, fr, pr.rect.x, pr.rect.y, pr.rect.w, pr.rect.h, multi_pane) catch {};
                w.collectPaneImages(p, pr.rect, fr.offset);
                p.unlock();
            }
            if (show_bar) {
                w.tab_infos.clearRetainingCapacity();
                for (w.workspace.tabs.items, 0..) |tab, ti| {
                    const tp = w.findPane(tab.active_pane);
                    const pane_title = if (tp) |p|
                        (if (p.state.term.title.items.len > 0) p.state.term.title.items else "shell")
                    else
                        "shell";
                    w.tab_infos.append(w.gpa, .{
                        .title = tab.title orelse pane_title,
                        .active = ti == w.workspace.active_tab,
                        .zoomed = tab.zoomed,
                        .pinned = tab.pinned,
                        .broadcast = w.broadcast_input and ti == w.workspace.active_tab,
                    }) catch {};
                }
                w.renderer.addTabBar(&w.font, w.tab_infos.items, gw, w.tabBarH(), active_colors) catch {};
            }
        }

        if (w.renderer.atlas_full) {
            w.renderer.clearAtlas();
            w.scheduleRender();
            return;
        }

        if (w.bell_until_ms > 0) {
            const now_m = wl_util.nowMs();
            if (now_m < w.bell_until_ms and w.cfg.bell_duration_ms > 0) {
                const rem = w.bell_until_ms - now_m;
                const a: u8 = @intCast(@min(96, (rem * 96) / w.cfg.bell_duration_ms));
                if (a > 0) {
                    w.renderer.overlay.append(w.gpa, .{
                        .x = 0,
                        .y = 0,
                        .w = @intCast(@max(0, gw)),
                        .h = @intCast(@max(0, gh)),
                        .kind = .solid,
                        .color = .{ w.cfg.bell_color.r, w.cfg.bell_color.g, w.cfg.bell_color.b, a },
                    }) catch {};
                }
                wl_util.setTimerNs(w.timer_lower, 16_000_000, 0);
            } else {
                w.bell_until_ms = 0;
            }
        }

        if (w.renderer.gpu.isDirectPresent()) {
            const fhash = w.renderer.gpu.frameHash(bg, w.renderer.back.items, w.renderer.front.items, w.renderer.overlay.items, w.draw_images.items);
            if (w.first_commit_done and w.renderer.gpu.isUnchanged(fhash)) {
                if (w.pty_dirty_seen) {
                    w.pty_dirty_seen = false;
                    w.recordLatency();
                }
                return;
            }
            // The EGL/Vulkan swap commits the surface, so viewport and frame callback must be set before it.
            if (w.viewport) |vp_obj| {
                c.wp_viewport_set_destination(vp_obj, @intCast(w.logical_w), @intCast(w.logical_h));
            }
            const cb = c.wl_surface_frame(w.surface);
            if (cb != null) {
                _ = c.wl_callback_add_listener(cb, &frame_listener, w);
                w.frame_cb = cb;
            }
            w.renderer.gpu.presentWithImages(bg, w.renderer.back.items, w.renderer.front.items, w.renderer.overlay.items, w.draw_images.items) catch {
                if (w.frame_cb) |fcb| {
                    c.wl_callback_destroy(fcb);
                    w.frame_cb = null;
                }
                return;
            };
            w.first_commit_done = true;
            if (!w.first_frame_logged) w.logFirstFrame();
            if (w.pty_dirty_seen) {
                w.pty_dirty_seen = false;
                w.recordLatency();
            }
            return;
        }

        w.renderer.gpu.presentWithImages(bg, w.renderer.back.items, w.renderer.front.items, w.renderer.overlay.items, w.draw_images.items) catch return;

        const shm_gpu = &w.renderer.gpu.shm;
        if (w.first_commit_done and shm_gpu.pending_damage.items.len == 0) return;

        const wl_buf = shm_gpu.currentBuffer() orelse return;
        c.wl_surface_attach(w.surface, wl_buf, 0, 0);
        if (!w.first_commit_done) {
            c.wl_surface_damage_buffer(w.surface, 0, 0, @intCast(shm_gpu.width), @intCast(shm_gpu.height));
            w.first_commit_done = true;
        } else {
            for (shm_gpu.pending_damage.items) |d| {
                c.wl_surface_damage_buffer(w.surface, d.x, d.y, d.w, d.h);
            }
        }
        if (w.viewport) |vp_obj| {
            c.wp_viewport_set_destination(vp_obj, @intCast(w.logical_w), @intCast(w.logical_h));
        }
        shm_gpu.markCommitted();
        const cb = c.wl_surface_frame(w.surface);
        if (cb != null) {
            _ = c.wl_callback_add_listener(cb, &frame_listener, w);
            w.frame_cb = cb;
        }
        c.wl_surface_commit(w.surface);
        if (!w.first_frame_logged) {
            _ = c.wl_display_flush(w.app.display);
            w.logFirstFrame();
        }
        if (w.pty_dirty_seen) {
            w.pty_dirty_seen = false;
            w.recordLatency();
        }
    }

    pub fn applyResize(w: *Window, lw: u32, lh: u32) void {
        if (lw == 0 or lh == 0) return;
        w.logical_w = lw;
        w.logical_h = lh;
        const ps = w.physSize(lw, lh);
        w.renderer.gpu.resize(ps[0], ps[1]) catch return;
        w.updateSurfaceOpacity();
        w.relayout();
    }

    pub fn reloadFontForScale(w: *Window, pt_size: f32) void {
        const clamped = std.math.clamp(pt_size, 6.0, 96.0);
        const scale = if (w.cfg.modules.fractional_scale.enabled) @as(f32, @floatFromInt(w.scale_120)) / 120.0 else 1.0;
        const ap = w.activePane();
        const fam = ap.font_family_override orelse w.cfg.font_family;
        var spec = fontSpec(&w.cfg);
        spec.normal = fam;
        if (ap.font_family_override != null) {
            spec.bold = null;
            spec.italic = null;
            spec.bold_italic = null;
        }
        if (Font.acquireSpec(&w.app.font_cache, spec, clamped * 96.0 / 72.0 * scale, w.cfg.modules.ligatures.enabled, w.cfg.modules.color_emoji.enabled)) |nf| {
            const same_fam = if (w.active_font_family) |af| std.mem.eql(u8, af, fam) else false;
            if (nf.shared == w.font.shared and nf.ligatures == w.font.ligatures and nf.color_emoji == w.font.color_emoji and same_fam and w.active_font_size == clamped) {
                var dup = nf;
                dup.deinit();
                w.renderer.cache_valid = false;
                w.scheduleRender();
                return;
            }
            w.font.deinit();
            w.font = nf;
            ap.state.font_size = clamped;
            if (ap.font_size_override != null) ap.font_size_override = clamped;
            if (w.active_font_family) |old| w.gpa.free(old);
            w.active_font_family = w.gpa.dupe(u8, fam) catch null;
            w.active_font_size = clamped;
            w.renderer.clearAtlas();
            w.relayout();
        } else |_| {
            w.renderer.cache_valid = false;
            w.relayout();
        }
    }

    pub fn syncFontForActivePane(w: *Window) void {
        const ap = w.activePane();
        const want_fam = ap.font_family_override orelse w.cfg.font_family;
        const want_pt = ap.font_size_override orelse ap.state.font_size;
        const same_fam = if (w.active_font_family) |af| std.mem.eql(u8, af, want_fam) else false;
        if (same_fam and w.active_font_size == want_pt) return;
        const scale = if (w.cfg.modules.fractional_scale.enabled) @as(f32, @floatFromInt(w.scale_120)) / 120.0 else 1.0;
        var spec = fontSpec(&w.cfg);
        spec.normal = want_fam;
        if (ap.font_family_override != null) {
            spec.bold = null;
            spec.italic = null;
            spec.bold_italic = null;
        }
        if (Font.acquireSpec(&w.app.font_cache, spec, want_pt * 96.0 / 72.0 * scale, w.cfg.modules.ligatures.enabled, w.cfg.modules.color_emoji.enabled)) |nf| {
            w.font.deinit();
            w.font = nf;
            if (w.active_font_family) |old| w.gpa.free(old);
            w.active_font_family = w.gpa.dupe(u8, want_fam) catch null;
            w.active_font_size = want_pt;
            w.renderer.clearAtlas();
            w.relayout();
        } else |_| {}
    }

    pub fn applyThemeEntry(w: *Window, entry: config.themes.ThemeEntry, commit: bool) void {
        for (w.panes.items) |pane| {
            var tfx: appmod.Effects = .{};
            pane.lock();
            if (!commit and pane.preview_saved_palette == null) {
                pane.preview_saved_palette = pane.state.term.base_colors;
                pane.preview_saved_dark = pane.state.term.is_dark;
            }
            if (commit) {
                pane.preview_saved_palette = null;
                if (entry.is_dark) {
                    pane.state.dark_palette = entry.palette;
                } else {
                    pane.state.light_palette = entry.palette;
                }
            }
            pane.state.term.base_colors = entry.palette;
            pane.state.term.colors = entry.palette;
            pane.state.term.palette_gen +%= 1;
            pane.state.term.setColorScheme(entry.is_dark);
            if (commit and pane.state.term.reply.items.len > 0) {
                tfx.appendWrite(pane.state.term.reply.items);
                pane.state.term.reply.clearRetainingCapacity();
            }
            pane.unlock();
            if (tfx.write_len > 0) pane.pty.write(tfx.writeSlice());
        }
        w.scheduleRender();
    }

    pub fn revertThemePreview(w: *Window) void {
        for (w.panes.items) |pane| {
            pane.lock();
            if (pane.preview_saved_palette) |saved| {
                pane.state.term.base_colors = saved;
                pane.state.term.colors = saved;
                pane.state.term.palette_gen +%= 1;
                pane.state.term.is_dark = pane.preview_saved_dark;
                pane.preview_saved_palette = null;
            }
            pane.unlock();
        }
        w.scheduleRender();
    }

    pub fn applyProfileToPane(w: *Window, p: *Pane, prof: *const config.Profile, tab_idx: ?usize) void {
        if (prof.font_family) |ff| {
            if (p.font_family_override) |old| w.gpa.free(old);
            p.font_family_override = w.gpa.dupe(u8, ff) catch null;
        }
        if (prof.font_size) |fs| {
            const clamped = std.math.clamp(fs, 6.0, 96.0);
            p.font_size_override = clamped;
            p.state.font_size = clamped;
        }
        if (prof.theme) |tname| {
            var t_arena = std.heap.ArenaAllocator.init(w.gpa);
            defer t_arena.deinit();
            const sys: config.System = .{ .io = w.app.io, .env = w.app.env };
            if (config.themes.resolveTheme(t_arena.allocator(), sys, tname)) |entry| {
                var tfx: appmod.Effects = .{};
                p.lock();
                if (entry.is_dark) {
                    p.state.dark_palette = entry.palette;
                } else {
                    p.state.light_palette = entry.palette;
                }
                p.state.term.base_colors = entry.palette;
                p.state.term.colors = entry.palette;
                p.state.term.palette_gen +%= 1;
                p.state.term.setColorScheme(entry.is_dark);
                if (p.state.term.reply.items.len > 0) {
                    tfx.appendWrite(p.state.term.reply.items);
                    p.state.term.reply.clearRetainingCapacity();
                }
                p.unlock();
                if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
            }
        }
        if (prof.title) |t| {
            if (tab_idx) |ti| w.workspace.renameTab(ti, t) catch {};
        }
        if (prof.opacity) |op| {
            w.opacity = std.math.clamp(op, 0.10, 1.0);
            w.updateSurfaceOpacity();
        }
    }

    pub fn clearDrags(w: *Window) void {
        w.drag_divider = null;
        w.drag_tab = null;
        w.drag_scrollbar_pane = null;
    }

    pub fn writeInput(w: *Window, active_pane: *Pane, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (!w.broadcast_input) {
            active_pane.pty.write(bytes);
            return;
        }
        for (w.panes.items) |pane| {
            if (w.workspace.activeTabContainsPane(pane.id)) {
                pane.pty.write(bytes);
            }
        }
    }

    pub fn setBroadcastInput(w: *Window, on: bool) void {
        if (w.broadcast_input == on) return;
        w.broadcast_input = on;
        w.workspace.show_single_tab_bar = (w.cfg.modules.mux.show_tab_bar == .always) or on;
        w.relayout();
    }

    fn discardSpawnedPane(w: *Window, p: *Pane) void {
        for (w.panes.items, 0..) |item, idx| {
            if (item == p) {
                _ = w.panes.swapRemove(idx);
                break;
            }
        }
        _ = p.destroy();
    }

    pub fn newTab(w: *Window, argv: ?[]const []const u8) void {
        w.newTabWithCwd(argv, null);
    }

    pub fn newTabWithCwd(w: *Window, argv: ?[]const []const u8, cwd_override: ?[]const u8) void {
        w.clearDrags();
        const cmd = argv orelse w.cfg.shell;
        const ap = w.activePane();
        const p = w.spawnPane(cmd, cwd_override orelse w.cfg.cwd, null, ap.state.term.main.cols, ap.state.term.main.lines) catch return;
        w.workspace.newTab(p.id) catch {
            w.discardSpawnedPane(p);
            return;
        };
        w.syncFontForActivePane();
        w.relayout();
    }

    pub fn newTabWithProfile(w: *Window, prof: *const config.Profile, argv_override: ?[]const []const u8) void {
        w.newTabWithProfileAndCwd(prof, argv_override, null);
    }

    pub fn newTabWithProfileAndCwd(w: *Window, prof: *const config.Profile, argv_override: ?[]const []const u8, cwd_override: ?[]const u8) void {
        w.clearDrags();
        const cmd = argv_override orelse prof.shell orelse w.cfg.shell;
        const cwd = cwd_override orelse prof.cwd orelse w.cfg.cwd;
        const ap = w.activePane();
        const p = w.spawnPaneWithProfileEnv(cmd, cwd, null, prof.env, ap.state.term.main.cols, ap.state.term.main.lines) catch return;
        w.workspace.newTab(p.id) catch {
            w.discardSpawnedPane(p);
            return;
        };
        w.applyProfileToPane(p, prof, w.workspace.active_tab);
        w.syncFontForActivePane();
        w.relayout();
    }

    pub fn splitPane(w: *Window, dir: mux.SplitDir) void {
        w.splitPaneWithCwd(dir, null);
    }

    pub fn splitPaneWithCwd(w: *Window, dir: mux.SplitDir, cwd_override: ?[]const u8) void {
        w.clearDrags();
        const ap = w.activePane();
        const cols = if (dir == .horizontal) @max(2, ap.state.term.main.cols / 2) else ap.state.term.main.cols;
        const lines = if (dir == .vertical) @max(1, ap.state.term.main.lines / 2) else ap.state.term.main.lines;
        const p = w.spawnPane(w.cfg.shell, cwd_override orelse w.cfg.cwd, null, cols, lines) catch return;
        w.workspace.split(dir, p.id) catch {
            w.discardSpawnedPane(p);
            return;
        };
        w.relayout();
    }

    pub fn closePane(w: *Window, p: *Pane, force: bool) void {
        if (!force) {
            const tab = &w.workspace.tabs.items[w.workspace.active_tab];
            if (tab.pinned and tab.root.* == .leaf and tab.root.leaf == p.id) return;
        }
        w.clearDrags();
        const next = w.workspace.closePane(p.id);
        for (w.panes.items, 0..) |item, idx| {
            if (item == p) {
                _ = w.panes.swapRemove(idx);
                break;
            }
        }
        w.last_exit_code = p.destroy();
        if (next == null) {
            w.should_close = true;
        } else {
            w.syncFontForActivePane();
            w.relayout();
        }
    }

    pub fn pipeText(w: *Window, text: []const u8) void {
        if (text.len == 0) return;
        w.app.pipe_seq += 1;
        const rt = w.app.env.get("XDG_RUNTIME_DIR") orelse "/tmp";
        const path = std.fmt.allocPrint(w.gpa, "{s}/zterm-pipe-{d}-{d}.txt", .{ rt, linux.getpid(), w.app.pipe_seq }) catch return;
        defer w.gpa.free(path);
        const path_z = w.gpa.dupeSentinel(u8, path, 0) catch return;
        defer w.gpa.free(path_z);
        const fd_rc = linux.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(fd_rc) != .SUCCESS) return;
        const fd: linux.fd_t = @intCast(fd_rc);
        server.writeAll(fd, text) catch {};
        _ = linux.close(fd);
        const pager_cmd = if (w.cfg.modules.shell_integration.pipe_pager.len > 0)
            w.cfg.modules.shell_integration.pipe_pager
        else
            "\"${VISUAL:-${EDITOR:-${PAGER:-less}}}\" \"$1\"; rm -f \"$1\"";
        w.newTab(&.{ "/bin/sh", "-c", pager_cmd, "--", path });
    }

    fn paneCwd(ctx: ?*anyopaque, pid: mux.PaneId, gpa: std.mem.Allocator) ?[]u8 {
        const w: *Window = @ptrCast(@alignCast(ctx.?));
        const p = w.findPane(pid) orelse return null;
        p.lock();
        const osc7 = if (p.state.term.cwd.items.len > 0) gpa.dupe(u8, p.state.term.cwd.items) catch null else null;
        p.unlock();
        if (osc7) |raw| {
            if (std.mem.startsWith(u8, raw, "file://")) {
                const after = raw["file://".len..];
                if (std.mem.findScalar(u8, after, '/')) |slash| {
                    const clean = gpa.dupe(u8, after[slash..]) catch null;
                    gpa.free(raw);
                    if (clean) |cl| return cl;
                } else {
                    gpa.free(raw);
                }
            } else return raw;
        }
        return wl_util.readProcCwd(gpa, p.pty.pid);
    }

    fn resolveSessionPath(w: *const Window, override: ?[]const u8) ![]u8 {
        if (override) |p| if (p.len > 0) return w.gpa.dupe(u8, p);
        if (w.app.opts.session_path) |p| if (p.len > 0) return w.gpa.dupe(u8, p);
        if (w.cfg.session_file.len > 0) return w.gpa.dupe(u8, w.cfg.session_file);
        return wl_util.defaultSessionPath(w.gpa, w.app.env);
    }

    pub fn saveSession(w: *Window, path_override: ?[]const u8) ![]u8 {
        const path = try w.resolveSessionPath(path_override);
        errdefer w.gpa.free(path);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(w.gpa);
        try appmod.session.serialize(w.gpa, &w.workspace, w, paneCwd, &buf);
        if (std.fs.path.dirname(path)) |dir| {
            if (dir.len > 0) try std.Io.Dir.cwd().createDirPath(w.app.io, dir);
        }
        try std.Io.Dir.cwd().writeFile(w.app.io, .{ .sub_path = path, .data = buf.items });
        return path;
    }

    fn instantiateSavedNode(
        w: *Window,
        sn: *const appmod.session.SavedNode,
        new_panes: *std.ArrayList(*Pane),
        active_idx: usize,
        active_id: *?mux.PaneId,
    ) !*mux.Node {
        switch (sn.*) {
            .leaf => |lf| {
                const cwd: ?[]const u8 = if (lf.cwd.len > 0) lf.cwd else w.cfg.cwd;
                const p = try w.spawnPane(w.cfg.shell, cwd, null, w.cfg.cols, w.cfg.lines);
                errdefer _ = p.destroy();
                try new_panes.append(w.gpa, p);
                if (lf.id == active_idx or active_id.* == null) active_id.* = p.id;
                const n = try w.gpa.create(mux.Node);
                n.* = .{ .leaf = p.id };
                return n;
            },
            .split => |sp| {
                const a = try w.instantiateSavedNode(sp.a, new_panes, active_idx, active_id);
                errdefer a.destroy(w.gpa);
                const b = try w.instantiateSavedNode(sp.b, new_panes, active_idx, active_id);
                errdefer b.destroy(w.gpa);
                const n = try w.gpa.create(mux.Node);
                n.* = .{ .split = .{ .dir = sp.dir, .ratio = sp.ratio, .a = a, .b = b } };
                return n;
            },
        }
    }

    pub fn restoreSession(w: *Window, path_override: ?[]const u8) !void {
        const path = try w.resolveSessionPath(path_override);
        defer w.gpa.free(path);
        const text = try std.Io.Dir.cwd().readFileAlloc(w.app.io, path, w.gpa, .limited(4 << 20));
        defer w.gpa.free(text);
        var sess = try appmod.session.parse(w.gpa, text);
        defer sess.deinit(w.gpa);

        const old_len = w.panes.items.len;
        var new_panes: std.ArrayList(*Pane) = .empty;
        defer new_panes.deinit(w.gpa);
        var new_tabs: std.ArrayList(mux.Tab) = .empty;
        errdefer {
            for (new_tabs.items) |*t| t.deinit(w.gpa);
            new_tabs.deinit(w.gpa);
        }
        defer new_tabs.deinit(w.gpa);

        for (sess.tabs.items) |st| {
            var active_id: ?mux.PaneId = null;
            const root = try w.instantiateSavedNode(st.root, &new_panes, st.active_pane_idx, &active_id);
            const title_dup: ?[]u8 = if (st.title) |t| (if (t.len > 0) try w.gpa.dupe(u8, t) else null) else null;
            try new_tabs.append(w.gpa, .{
                .root = root,
                .active_pane = active_id orelse 1,
                .zoomed = st.zoomed,
                .pinned = st.pinned,
                .title = title_dup,
            });
        }

        // Swap workspace tabs to restored ones and destroy old panes.
        w.clearDrags();
        w.workspace.replaceTabs(new_tabs.items, sess.active_tab);
        var old_panes: std.ArrayList(*Pane) = .empty;
        defer old_panes.deinit(w.gpa);
        for (0..old_len) |_| {
            old_panes.append(w.gpa, w.panes.orderedRemove(0)) catch {};
        }
        for (old_panes.items) |op| _ = op.destroy();
        w.relayout();
    }

    pub fn applyEffects(w: *Window, p: *Pane, fx: *appmod.Effects) void {
        if (fx.write_len > 0) w.writeInput(p, fx.writeSlice());
        if (fx.copy) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.gpa);
            p.lock();
            const ok = p.state.copySelection(w.gpa, false, &out) catch false;
            p.unlock();
            if (ok) w.app.setClipboard(out.items);
        }
        if (fx.primary_copy) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.gpa);
            p.lock();
            const ok = p.state.copySelection(w.gpa, false, &out) catch false;
            p.unlock();
            if (ok) w.app.setPrimary(out.items);
        }
        if (fx.copyText()) |txt| w.app.setClipboard(txt);
        if (fx.copy_last_output) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.gpa);
            p.lock();
            const ok = p.state.extractLastOutput(w.gpa, &out) catch false;
            p.unlock();
            if (ok) w.app.setClipboard(out.items);
        }
        if (fx.pipe_last_output) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.gpa);
            p.lock();
            const ok = p.state.extractLastOutput(w.gpa, &out) catch false;
            p.unlock();
            if (ok) w.pipeText(out.items);
        }
        if (fx.pipe_scrollback) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.gpa);
            p.lock();
            const ok = p.state.extractScrollback(w.gpa, &out) catch false;
            p.unlock();
            if (ok) w.pipeText(out.items);
        }
        if (fx.paste) w.app.requestPaste(w, p, false);
        if (fx.primary_paste) w.app.requestPaste(w, p, true);
        if (fx.confirm_paste_raw or fx.confirm_paste_flat) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.gpa);
            p.lock();
            const ok = if (p.state.takePendingPaste(w.gpa, fx.confirm_paste_flat, &out)) true else |_| false;
            p.state.resetToBottom();
            p.unlock();
            if (ok) w.writeInput(p, out.items);
            w.scheduleRender();
        }
        if (fx.opacity_delta != 0) {
            w.opacity = std.math.clamp(w.opacity + fx.opacity_delta, 0.10, 1.0);
            w.updateSurfaceOpacity();
            w.scheduleRender();
        }
        if (fx.opacity_reset) {
            w.opacity = w.cfg.modules.appearance.opacity;
            w.updateSurfaceOpacity();
            w.scheduleRender();
        }
        if (fx.font_size) |sz| w.reloadFontForScale(sz);
        if (fx.toggle_theme) {
            var tfx: appmod.Effects = .{};
            p.lock();
            p.state.toggleTheme(&tfx);
            p.unlock();
            if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
            w.scheduleRender();
        }
        if (fx.choose_theme_open) {
            var t_arena = std.heap.ArenaAllocator.init(w.gpa);
            defer t_arena.deinit();
            const sys: config.System = .{ .io = w.app.io, .env = w.app.env };
            const list = config.themes.listThemes(t_arena.allocator(), sys) catch &config.themes.builtins;
            p.lock();
            p.preview_saved_palette = p.state.term.base_colors;
            p.preview_saved_dark = p.state.term.is_dark;
            p.state.picker.begin(w.gpa, .theme);
            for (list) |t| {
                const hint = if (t.builtin) (if (t.is_dark) "dark" else "light") else (if (t.is_dark) "dark (user)" else "light (user)");
                p.state.picker.addEntry(w.gpa, t.name, t.name, hint);
            }
            p.state.picker.finishOpen(w.gpa, w.cfg.color_scheme);
            p.state.overlay_gen +%= 1;
            p.unlock();
            w.scheduleRender();
        }
        if (fx.themePreview()) |tname| {
            var t_arena = std.heap.ArenaAllocator.init(w.gpa);
            defer t_arena.deinit();
            const sys: config.System = .{ .io = w.app.io, .env = w.app.env };
            if (config.themes.resolveTheme(t_arena.allocator(), sys, tname)) |entry| {
                w.applyThemeEntry(entry, false);
            }
        }
        if (fx.themeApply()) |tname| {
            var t_arena = std.heap.ArenaAllocator.init(w.gpa);
            defer t_arena.deinit();
            const sys: config.System = .{ .io = w.app.io, .env = w.app.env };
            if (config.themes.resolveTheme(t_arena.allocator(), sys, tname)) |entry| {
                w.applyThemeEntry(entry, true);
            } else {
                w.revertThemePreview();
            }
        }
        if (fx.theme_revert) w.revertThemePreview();
        if (fx.profile_picker_open) {
            p.lock();
            p.state.picker.begin(w.gpa, if (fx.profile_picker_window) .profile_window else .profile_tab);
            for (w.app.base_cfg.profiles) |prof| {
                const hint = prof.title orelse prof.theme orelse prof.cwd orelse "";
                p.state.picker.addEntry(w.gpa, prof.name, prof.name, hint);
            }
            p.state.picker.finishOpen(w.gpa, null);
            p.state.overlay_gen +%= 1;
            p.unlock();
            w.scheduleRender();
        }
        if (fx.profileLaunch()) |pname| {
            if (w.app.base_cfg.findProfile(pname)) |prof| {
                if (fx.profile_launch_window) {
                    _ = w.app.createWindowWithProfile(prof, null, prof.cwd, null, -1, null) catch {};
                } else {
                    w.newTabWithProfile(prof, null);
                }
            }
        }
        if (fx.reload_config) _ = w.app.reloadConfig();
        if (fx.new_tab) w.newTab(null);
        if (fx.close_pane) w.closePane(p, false);
        if (fx.next_tab) {
            w.clearDrags();
            w.workspace.nextTab();
            w.syncFontForActivePane();
            w.relayout();
        }
        if (fx.prev_tab) {
            w.clearDrags();
            w.workspace.prevTab();
            w.syncFontForActivePane();
            w.relayout();
        }
        if (fx.split_horizontal) w.splitPane(.horizontal);
        if (fx.split_vertical) w.splitPane(.vertical);
        if (fx.focus_pane) |dir| {
            const vp: mux.Rect = .{ .x = 0, .y = 0, .w = @intCast(w.renderer.gpu.getWidth()), .h = @intCast(w.renderer.gpu.getHeight()) };
            if (w.workspace.focusDir(dir, vp, w.tabBarH(), w.splitGap()) != null) w.scheduleRender();
        }
        if (fx.resize_pane) |dir| {
            if (w.workspace.resizeActivePane(dir, 0.05)) w.relayout();
        }
        if (fx.rename_tab_open) {
            const cur_title = w.workspace.tabs.items[w.workspace.active_tab].title;
            p.lock();
            p.state.openRenameTab(cur_title);
            p.unlock();
            w.scheduleRender();
        }
        if (fx.rename_tab_commit) {
            w.workspace.renameTab(w.workspace.active_tab, fx.renameTabText()) catch {};
            w.relayout();
        }
        if (fx.toggle_pin_tab) {
            _ = w.workspace.togglePinTab(w.workspace.active_tab);
            w.relayout();
        }
        if (fx.move_tab_delta != 0) {
            if (w.workspace.moveActiveTab(fx.move_tab_delta)) w.scheduleRender();
        }
        if (fx.toggle_pane_zoom) {
            w.workspace.toggleZoom();
            w.relayout();
        }
        if (fx.toggle_broadcast_input) {
            w.setBroadcastInput(!w.broadcast_input);
        }
        if (fx.fullscreen) {
            w.fullscreen = !w.fullscreen;
            if (w.fullscreen) c.xdg_toplevel_set_fullscreen(w.toplevel, null) else c.xdg_toplevel_unset_fullscreen(w.toplevel);
        }
        if (fx.maximize) {
            w.maximized = !w.maximized;
            if (w.maximized) c.xdg_toplevel_set_maximized(w.toplevel) else c.xdg_toplevel_unset_maximized(w.toplevel);
        }
        if (fx.minimize) c.xdg_toplevel_set_minimized(w.toplevel);
        if (fx.new_window) {
            _ = w.app.createWindow(w.cfg.shell, w.cfg.cwd, null, -1, null) catch {};
        }
        if (fx.openUrl()) |uri| w.app.openLink(uri);
        if (fx.openPath()) |fp| w.app.openPath(fp);
        if (fx.hint_cmd) |hcmd| {
            const arg = fx.hintArg();
            var expanded: std.ArrayList([]const u8) = .empty;
            defer expanded.deinit(w.gpa);
            var used = false;
            for (hcmd) |tok| {
                if (std.mem.eql(u8, tok, "{}")) {
                    expanded.append(w.gpa, arg) catch {};
                    used = true;
                } else {
                    expanded.append(w.gpa, tok) catch {};
                }
            }
            if (!used and arg.len > 0) expanded.append(w.gpa, arg) catch {};
            if (expanded.items.len > 0) wl_util.spawnDetached(w.gpa, w.app.env, expanded.items[0], expanded.items);
        }
        if (fx.save_session) {
            if (w.saveSession(null)) |sp| w.gpa.free(sp) else |_| {}
        }
        if (fx.restore_session) {
            w.restoreSession(null) catch {};
        }
        if (fx.detach_session) {
            if (w.app.opts.server_mode and w.session_name != null) w.should_detach = true;
        }
        if (fx.config_editor_open) w.openConfigEditor();
        if (fx.config_editor_preview) w.previewConfigEditor();
        if (fx.config_editor_validate) _ = w.validateConfigEditor();
        if (fx.config_editor_save) {
            if (w.saveConfigEditor()) w.scheduleRender();
        }
        if (fx.config_editor_revert) w.revertConfigEditor(true);
        if (fx.quit) w.should_close = true;
        if (fx.redraw) w.scheduleRender();
    }

    pub fn openConfigEditor(w: *Window) void {
        const ap = w.activePane();
        if (w.editor_saved_cfg == null) {
            w.editor_saved_cfg = w.cfg;
            w.editor_saved_opacity = w.opacity;
            w.editor_saved_blur = w.blur;
            w.editor_saved_font_size = ap.state.font_size;
            w.editor_saved_panes.clearRetainingCapacity();
            for (w.panes.items) |pane| {
                pane.lock();
                w.editor_saved_panes.append(w.gpa, .{
                    .id = pane.id,
                    .cfg = pane.state.cfg,
                    .font_size = pane.state.font_size,
                    .base_colors = pane.state.term.base_colors,
                    .dark_palette = pane.state.dark_palette,
                    .light_palette = pane.state.light_palette,
                    .is_dark = pane.state.term.is_dark,
                }) catch {};
                pane.unlock();
            }
        }
        var t_arena = std.heap.ArenaAllocator.init(w.gpa);
        defer t_arena.deinit();
        const sys: config.System = .{ .io = w.app.io, .env = w.app.env };
        const themes = config.themes.listThemes(t_arena.allocator(), sys) catch &config.themes.builtins;
        var names: std.ArrayList([]const u8) = .empty;
        for (themes) |t| names.append(t_arena.allocator(), t.name) catch {};
        const cur_theme: []const u8 = w.cfg.color_scheme orelse (if (ap.state.term.is_dark) "dark" else "light");

        ap.lock();
        ap.state.editor.open(w.gpa, &w.cfg, cur_theme, names.items);
        ap.state.overlay_gen +%= 1;
        ap.unlock();
        w.scheduleRender();
    }

    pub fn previewConfigEditor(w: *Window) void {
        const ap = w.activePane();
        ap.lock();
        const d = &ap.state.editor.draft;
        const fam_dup = w.gpa.dupe(u8, d.font_family.items) catch null;
        const title_dup = w.gpa.dupe(u8, d.title.items) catch null;
        const theme_copy = w.gpa.dupe(u8, d.theme_name.items) catch null;

        const old_fam = w.cfg.font_family;
        const old_aa = w.cfg.font_antialias;
        const old_hint = w.cfg.font_hinting;
        const old_thick = w.cfg.font_thickness;
        const old_lig = w.cfg.modules.ligatures.enabled;
        const old_emoji = w.cfg.modules.color_emoji.enabled;
        const old_ox = w.cfg.font_offset_x;
        const old_oy = w.cfg.font_offset_y;
        const old_sz = ap.state.font_size;

        if (fam_dup) |fd| {
            if (w.editor_owned_font_family) |prev| w.gpa.free(prev);
            w.editor_owned_font_family = fd;
            w.cfg.font_family = fd;
        }
        if (title_dup) |td| {
            if (w.editor_owned_title) |prev| w.gpa.free(prev);
            w.editor_owned_title = td;
            w.cfg.title = td;
        }

        w.cfg.opacity = d.opacity;
        w.cfg.opacity_cells = d.opacity_cells;
        w.cfg.blur = d.blur;
        w.cfg.pad_x = d.pad_x;
        w.cfg.pad_y = d.pad_y;
        w.cfg.dynamic_padding = d.dynamic_padding;
        w.cfg.gamma_blending = d.gamma_blending;
        w.cfg.font_size = d.font_size;
        w.cfg.font_antialias = d.antialias;
        w.cfg.font_hinting = d.hinting;
        w.cfg.font_thickness = d.thickness;
        w.cfg.font_contrast = d.contrast;
        w.cfg.ligatures = d.ligatures;
        w.cfg.font_offset_x = d.offset_x;
        w.cfg.font_offset_y = d.offset_y;
        w.cfg.cursor.shape = d.cursor_shape;
        w.cfg.cursor.blink = d.cursor_blink;
        w.cfg.blink_interval = d.blink_interval;
        w.cfg.unfocused_hollow = d.unfocused_hollow;
        w.cfg.history = d.history;
        w.cfg.scroll_multiplier = d.scroll_multiplier;
        w.cfg.copy_on_select = d.copy_on_select;
        w.cfg.dynamic_title = d.dynamic_title;
        w.cfg.live_reload = d.live_reload;
        w.cfg.save_session = d.save_session;

        w.cfg.modules.appearance.opacity = d.opacity;
        w.cfg.modules.appearance.opacity_cells = d.opacity_cells;
        w.cfg.modules.appearance.blur = d.blur;
        w.cfg.modules.renderer.gamma_blending = d.gamma_blending;
        w.cfg.modules.ligatures.enabled = d.ligatures;
        w.cfg.modules.mux.show_tab_bar = d.show_tab_bar;
        w.cfg.modules.mux.split_gap = d.split_gap;
        w.cfg.modules.links.enabled = d.mod_links;
        w.cfg.modules.hints.enabled = d.mod_hints;
        w.cfg.modules.search.enabled = d.mod_search;
        w.cfg.modules.vi_mode.enabled = d.mod_vi_mode;
        w.cfg.modules.command_palette.enabled = d.mod_command_palette;
        w.cfg.modules.mux.enabled = d.mod_mux;
        w.cfg.modules.shell_integration.enabled = d.mod_shell_integration;
        w.cfg.modules.notifications.enabled = d.mod_notifications;
        w.cfg.modules.paste_guard.enabled = d.mod_paste_guard;
        w.cfg.modules.graphics.enabled = d.mod_graphics;
        w.cfg.modules.boxdraw.enabled = d.mod_boxdraw;
        w.cfg.modules.color_emoji.enabled = d.mod_color_emoji;
        w.cfg.modules.primary_selection.enabled = d.mod_primary_selection;
        w.cfg.modules.fractional_scale.enabled = d.mod_fractional_scale;
        w.cfg.modules.ime.enabled = d.mod_ime;
        w.cfg.modules.kitty_keyboard.enabled = d.mod_kitty_keyboard;

        const want_sz = d.font_size;
        const need_font = !std.mem.eql(u8, old_fam, w.cfg.font_family) or
            old_aa != w.cfg.font_antialias or
            old_hint != w.cfg.font_hinting or
            @abs(old_thick - w.cfg.font_thickness) > 0.0005 or
            old_lig != w.cfg.modules.ligatures.enabled or
            old_emoji != w.cfg.modules.color_emoji.enabled or
            old_ox != w.cfg.font_offset_x or
            old_oy != w.cfg.font_offset_y or
            @abs(old_sz - want_sz) > 0.01;
        ap.unlock();

        defer if (theme_copy) |tc| w.gpa.free(tc);
        w.opacity = w.cfg.opacity;
        w.blur = w.cfg.blur;
        w.workspace.show_single_tab_bar = (w.cfg.modules.mux.show_tab_bar == .always);
        w.renderer.gpu.setGammaBlending(w.cfg.modules.renderer.gamma_blending);
        w.renderer.gpu.setTextContrast(w.cfg.font_contrast);
        w.updateSurfaceOpacity();

        if (w.cfg.cursor.blink) {
            const iv = @as(u64, w.cfg.blink_interval) * 1_000_000;
            wl_util.setTimerNs(w.blink_fd, iv, iv);
        } else {
            wl_util.disarmTimer(w.blink_fd);
        }

        if (!w.cfg.dynamic_title) {
            if (w.gpa.dupeSentinel(u8, w.cfg.title, 0) catch null) |tz| {
                defer w.gpa.free(tz);
                c.xdg_toplevel_set_title(w.toplevel, tz.ptr);
            }
        }

        for (w.panes.items) |pane| {
            pane.lock();
            pane.state.cfg = w.cfg;
            pane.state.font_size = want_sz;
            pane.state.syncModules();
            if (!w.cfg.cursor.blink) pane.state.cursor_on = true;
            pane.unlock();
        }

        if (theme_copy) |tname| {
            if (std.mem.eql(u8, tname, "dark") or std.mem.eql(u8, tname, "light")) {
                const want_dark = std.mem.eql(u8, tname, "dark");
                for (w.panes.items) |pane| {
                    pane.lock();
                    pane.state.setTheme(want_dark, null);
                    pane.unlock();
                }
            } else {
                var t_arena = std.heap.ArenaAllocator.init(w.gpa);
                defer t_arena.deinit();
                const sys: config.System = .{ .io = w.app.io, .env = w.app.env };
                if (config.themes.resolveTheme(t_arena.allocator(), sys, tname)) |entry| {
                    w.applyThemeEntry(entry, false);
                }
            }
        }

        if (need_font) {
            w.reloadFontForScale(want_sz);
        } else {
            w.relayout();
        }
        w.scheduleRender();
    }

    fn buildValidatedEditorToml(w: *Window, ap: *Pane) ?[]u8 {
        const orig = std.Io.Dir.cwd().readFileAlloc(w.app.io, w.app.cfg_path, w.gpa, .limited(4 << 20)) catch |err| switch (err) {
            error.FileNotFound => w.gpa.dupe(u8, config.template_toml) catch return null,
            else => {
                ap.lock();
                ap.state.editor.setStatus("Cannot read config file", false, true);
                ap.unlock();
                return null;
            },
        };
        defer w.gpa.free(orig);

        ap.lock();
        const patched = ap.state.editor.renderPatchedToml(w.gpa, orig) catch {
            ap.state.editor.setStatus("Failed to build TOML", false, true);
            ap.unlock();
            return null;
        };
        const dirty = ap.state.editor.dirtyCount();
        ap.unlock();

        var rep = config.validate.checkTomlString(w.gpa, w.app.cfg_path, patched) catch {
            w.gpa.free(patched);
            return null;
        };
        defer rep.deinit(w.gpa);

        if (!rep.ok()) {
            const d = rep.diagnostics.items[0];
            var msg_buf: [200]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "line {d}: {s}", .{ d.line, d.message }) catch "Validation failed";
            ap.lock();
            ap.state.editor.setStatus(msg, false, true);
            ap.unlock();
            w.gpa.free(patched);
            return null;
        }

        var msg_buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Valid ({d} changes)", .{dirty}) catch "Valid";
        ap.lock();
        ap.state.editor.setStatus(msg, true, false);
        ap.unlock();
        return patched;
    }

    pub fn validateConfigEditor(w: *Window) bool {
        const ap = w.activePane();
        const patched = w.buildValidatedEditorToml(ap) orelse {
            w.scheduleRender();
            return false;
        };
        w.gpa.free(patched);
        w.scheduleRender();
        return true;
    }

    pub fn saveConfigEditor(w: *Window) bool {
        const ap = w.activePane();
        const patched = w.buildValidatedEditorToml(ap) orelse {
            w.scheduleRender();
            return false;
        };
        defer w.gpa.free(patched);

        if (std.fs.path.dirname(w.app.cfg_path)) |dir| {
            if (dir.len > 0) std.Io.Dir.cwd().createDirPath(w.app.io, dir) catch {};
        }

        const tmp_path = std.fmt.allocPrint(w.gpa, "{s}.tmp.{d}", .{ w.app.cfg_path, linux.getpid() }) catch return false;
        defer w.gpa.free(tmp_path);

        var saved_ok = false;
        if (std.Io.Dir.cwd().writeFile(w.app.io, .{ .sub_path = tmp_path, .data = patched })) {
            if (std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), w.app.cfg_path, w.app.io)) {
                saved_ok = true;
            } else |_| {
                std.Io.Dir.cwd().deleteFile(w.app.io, tmp_path) catch {};
                if (std.Io.Dir.cwd().writeFile(w.app.io, .{ .sub_path = w.app.cfg_path, .data = patched })) {
                    saved_ok = true;
                } else |_| {}
            }
        } else |_| {}

        if (!saved_ok) {
            ap.lock();
            ap.state.editor.setStatus("Failed to write config file", false, true);
            ap.unlock();
            w.scheduleRender();
            return false;
        }

        ap.lock();
        ap.state.editor.commitSaved(w.gpa);
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Saved: {s}", .{std.fs.path.basename(w.app.cfg_path)}) catch "Saved";
        ap.state.editor.setStatus(msg, true, false);
        ap.unlock();

        // Reload through canonical config loader so cfg_arena owns all slices cleanly.
        _ = w.app.reloadConfig();

        w.editor_saved_cfg = w.cfg;
        w.editor_saved_opacity = w.opacity;
        w.editor_saved_blur = w.blur;
        w.editor_saved_font_size = ap.state.font_size;
        w.editor_saved_panes.clearRetainingCapacity();
        for (w.panes.items) |pane| {
            pane.lock();
            w.editor_saved_panes.append(w.gpa, .{
                .id = pane.id,
                .cfg = pane.state.cfg,
                .font_size = pane.state.font_size,
                .base_colors = pane.state.term.base_colors,
                .dark_palette = pane.state.dark_palette,
                .light_palette = pane.state.light_palette,
                .is_dark = pane.state.term.is_dark,
            }) catch {};
            pane.unlock();
        }
        w.scheduleRender();
        return true;
    }

    pub fn revertConfigEditor(w: *Window, close_after: bool) void {
        if (w.editor_saved_cfg) |saved| {
            w.cfg = saved;
            w.opacity = w.editor_saved_opacity;
            w.blur = w.editor_saved_blur;
            w.workspace.show_single_tab_bar = (w.cfg.modules.mux.show_tab_bar == .always);
            w.renderer.gpu.setGammaBlending(w.cfg.modules.renderer.gamma_blending);
            w.renderer.gpu.setTextContrast(w.cfg.font_contrast);
            w.updateSurfaceOpacity();
            if (w.cfg.cursor.blink) {
                const iv = @as(u64, w.cfg.blink_interval) * 1_000_000;
                wl_util.setTimerNs(w.blink_fd, iv, iv);
            } else {
                wl_util.disarmTimer(w.blink_fd);
            }
            for (w.panes.items) |pane| {
                pane.lock();
                for (w.editor_saved_panes.items) |sp| {
                    if (sp.id == pane.id) {
                        pane.state.cfg = sp.cfg;
                        pane.state.font_size = sp.font_size;
                        pane.state.term.base_colors = sp.base_colors;
                        pane.state.term.colors = sp.base_colors;
                        pane.state.dark_palette = sp.dark_palette;
                        pane.state.light_palette = sp.light_palette;
                        pane.state.term.is_dark = sp.is_dark;
                        pane.state.term.palette_gen +%= 1;
                        pane.preview_saved_palette = null;
                        pane.state.syncModules();
                        break;
                    }
                }
                pane.unlock();
            }
            w.reloadFontForScale(w.editor_saved_font_size);
        }

        if (close_after) {
            const ap = w.activePane();
            ap.lock();
            ap.state.editor.revertAll(w.gpa);
            ap.state.editor.close();
            ap.state.overlay_gen +%= 1;
            ap.unlock();
            w.editor_saved_cfg = null;
            w.editor_saved_panes.clearRetainingCapacity();
            if (w.editor_owned_font_family) |ff| {
                w.gpa.free(ff);
                w.editor_owned_font_family = null;
            }
            if (w.editor_owned_title) |tt| {
                w.gpa.free(tt);
                w.editor_owned_title = null;
            }
        }
        w.scheduleRender();
    }

    pub fn teardownDisplay(w: *Window) void {
        const epfd = w.app.epfd;
        wl_util.epollDel(epfd, w.timer_lower);
        wl_util.epollDel(epfd, w.timer_upper);
        wl_util.epollDel(epfd, w.blink_fd);
        if (w.client_fd >= 0) wl_util.epollDel(epfd, w.client_fd);
        // Tear down Wayland surface first so closing/detaching finishes visually in <1 ms.
        if (w.frame_cb) |cb| c.wl_callback_destroy(cb);
        if (w.bg_effect) |be| c.ext_background_effect_surface_v1_destroy(be);
        if (w.frac_scale) |fs| c.wp_fractional_scale_v1_destroy(fs);
        if (w.viewport) |vp| c.wp_viewport_destroy(vp);
        if (w.decoration) |d| c.zxdg_toplevel_decoration_v1_destroy(d);
        c.xdg_toplevel_destroy(w.toplevel);
        c.xdg_surface_destroy(w.xdg_surface);
        c.wl_surface_destroy(w.surface);
        _ = c.wl_display_flush(w.app.display);
        w.draw_images.deinit(w.gpa);
        w.pane_rects.deinit(w.gpa);
        w.tab_infos.deinit(w.gpa);
        w.editor_saved_panes.deinit(w.gpa);
        if (w.editor_owned_font_family) |ff| {
            w.gpa.free(ff);
            w.editor_owned_font_family = null;
        }
        if (w.editor_owned_title) |tt| {
            w.gpa.free(tt);
            w.editor_owned_title = null;
        }
        _ = linux.close(w.timer_lower);
        _ = linux.close(w.timer_upper);
        _ = linux.close(w.blink_fd);
        w.renderer.gpu.deinit();
        w.renderer.deinit();
        if (w.active_font_family) |ff| {
            w.gpa.free(ff);
            w.active_font_family = null;
        }
        w.active_font_size = 0;
        w.font.deinit();
    }

    pub fn detachIntoSession(w: *Window) DetachedSession {
        w.teardownDisplay();
        if (w.client_fd >= 0) {
            server.sendExit(w.client_fd, 0);
            w.client_fd = -1;
        }
        for (w.panes.items) |p| p.win = null;
        const ds: DetachedSession = .{
            .name = w.session_name.?,
            .workspace = w.workspace,
            .panes = w.panes,
            .next_pane_id = w.next_pane_id,
            .cfg = w.cfg,
            .logical_w = w.logical_w,
            .logical_h = w.logical_h,
            .opacity = w.opacity,
            .blur = w.blur,
            .runs_command = w.runs_command,
        };
        w.gpa.destroy(w);
        return ds;
    }

    pub fn destroy(w: *Window) void {
        w.teardownDisplay();
        for (w.panes.items) |p| {
            w.last_exit_code = p.destroy();
        }
        w.panes.deinit(w.gpa);
        w.workspace.deinit();
        if (w.session_name) |sn| w.gpa.free(sn);
        if (w.client_fd >= 0) {
            server.sendExit(w.client_fd, w.last_exit_code);
            w.client_fd = -1;
        }
        w.gpa.destroy(w);
    }
};

fn onFrameDone(data: ?*anyopaque, cb: ?*c.wl_callback, _: u32) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(data.?));
    if (cb) |ptr| c.wl_callback_destroy(ptr);
    w.frame_cb = null;
    if (w.dirty.load(.acquire)) w.renderNow();
}

pub const frame_listener = c.wl_callback_listener{ .done = onFrameDone };

fn onFracScale(data: ?*anyopaque, _: ?*c.wp_fractional_scale_v1, scale: u32) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(data.?));
    if (scale == 0 or scale == w.scale_120) return;
    w.scale_120 = scale;
    const pt = w.activePane().state.font_size;
    w.reloadFontForScale(pt);
    w.applyResize(w.logical_w, w.logical_h);
}

pub const frac_scale_listener = c.wp_fractional_scale_v1_listener{ .preferred_scale = onFracScale };

fn onBgEffectCaps(data: ?*anyopaque, _: ?*c.ext_background_effect_manager_v1, flags: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.blur_supported = (flags & c.EXT_BACKGROUND_EFFECT_MANAGER_V1_CAPABILITY_BLUR) != 0;
    for (app.windows.items) |w| w.updateSurfaceOpacity();
}

pub const bg_effect_mgr_listener = c.ext_background_effect_manager_v1_listener{ .capabilities = onBgEffectCaps };

fn onXdgSurfaceConfigure(data: ?*anyopaque, xs: ?*c.xdg_surface, serial: u32) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(data.?));
    c.xdg_surface_ack_configure(xs, serial);
    w.configured = true;
    if (w.pending_w > 0 and w.pending_h > 0) {
        w.applyResize(w.pending_w, w.pending_h);
        w.pending_w = 0;
        w.pending_h = 0;
    }
    w.renderNow();
}

pub const xdg_surface_listener = c.xdg_surface_listener{ .configure = onXdgSurfaceConfigure };

fn onXdgToplevelConfigure(data: ?*anyopaque, _: ?*c.xdg_toplevel, width: i32, height: i32, _: ?*c.wl_array) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(data.?));
    if (width > 0 and height > 0) {
        w.pending_w = @intCast(width);
        w.pending_h = @intCast(height);
    }
}

fn onXdgToplevelClose(data: ?*anyopaque, _: ?*c.xdg_toplevel) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(data.?));
    w.should_close = true;
}

fn onXdgToplevelConfigureBounds(_: ?*anyopaque, _: ?*c.xdg_toplevel, _: i32, _: i32) callconv(.c) void {}
fn onXdgToplevelWmCaps(_: ?*anyopaque, _: ?*c.xdg_toplevel, _: ?*c.wl_array) callconv(.c) void {}

pub const xdg_toplevel_listener = c.xdg_toplevel_listener{
    .configure = onXdgToplevelConfigure,
    .close = onXdgToplevelClose,
    .configure_bounds = onXdgToplevelConfigureBounds,
    .wm_capabilities = onXdgToplevelWmCaps,
};

fn onWmPing(_: ?*anyopaque, wm: ?*c.xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(wm, serial);
}

pub const wm_base_listener = c.xdg_wm_base_listener{ .ping = onWmPing };
