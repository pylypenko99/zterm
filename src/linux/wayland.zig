//! Linux Wayland front end supporting standalone and multi-window `--server` modes,
//! shared FontCache, tabs & split panes, Kitty/Sixel images, Primary Selection,
//! Fractional Scaling, IME (text-input-v3), background opacity/blur, IPC (`zterm msg`),
//! desktop notifications, and optional EGL/GLES2 acceleration.
const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const core = @import("core");
const appmod = @import("app");
const config = @import("config");
const input = @import("input");
const render = @import("render");
const Pty = @import("pty.zig").Pty;
const fontmod = @import("font.zig");
const FontCache = fontmod.FontCache;
const Font = fontmod.Font;
const gpu_mod = @import("gpu.zig");
const LinuxGpu = gpu_mod.LinuxGpu;
const DrawImage = gpu_mod.DrawImage;
const server = @import("server.zig");

const Renderer = render.RendererFor(LinuxGpu, Font);
const mux = appmod.mux;

pub const Options = struct {
    server_mode: bool = false,
    socket_path: ?[]const u8 = null,
    cols: ?usize = null,
    lines: ?usize = null,
    history: ?usize = null,
    renderer: ?config.RendererMode = null,
    opacity: ?f32 = null,
    blur: bool = false,
    theme: ?config.Theme = null,
    command: []const []const u8 = &.{},
    log_render_timer: bool = false,
};

fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn setTimerNs(fd: linux.fd_t, initial_ns: u64, interval_ns: u64) void {
    var spec: linux.itimerspec = .{
        .it_value = .{ .sec = @intCast(initial_ns / std.time.ns_per_s), .nsec = @intCast(initial_ns % std.time.ns_per_s) },
        .it_interval = .{ .sec = @intCast(interval_ns / std.time.ns_per_s), .nsec = @intCast(interval_ns % std.time.ns_per_s) },
    };
    _ = linux.timerfd_settime(fd, .{}, &spec, null);
}

fn disarmTimer(fd: linux.fd_t) void {
    setTimerNs(fd, 0, 0);
}

fn drainFd(fd: linux.fd_t) void {
    var buf: [64]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
    }
}

fn createEventFd() !linux.fd_t {
    const rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.EventFd;
    return @intCast(rc);
}

fn createTimerFd() !linux.fd_t {
    const rc = linux.timerfd_create(.MONOTONIC, .{ .NONBLOCK = true, .CLOEXEC = true });
    if (linux.errno(rc) != .SUCCESS) return error.TimerFd;
    return @intCast(rc);
}

fn epollAdd(epfd: linux.fd_t, fd: linux.fd_t) void {
    var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .fd = fd } };
    _ = linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, fd, &ev);
}

fn epollDel(epfd: linux.fd_t, fd: linux.fd_t) void {
    _ = linux.epoll_ctl(epfd, linux.EPOLL.CTL_DEL, fd, null);
}

fn kittyFileLoader(ctx: ?*anyopaque, path: []const u8, is_temp: bool, gpa: std.mem.Allocator) ?[]u8 {
    _ = ctx;
    if (path.len == 0 or path.len > 4096) return null;
    // Security: restrict reads to safe temp/cache paths.
    const safe_prefix = std.mem.startsWith(u8, path, "/tmp/") or std.mem.startsWith(u8, path, "/run/user/");
    if (!safe_prefix) return null;
    const path_z = gpa.dupeSentinel(u8, path, 0) catch return null;
    defer gpa.free(path_z);
    const fd_rc = linux.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer {
        _ = linux.close(fd);
        if (is_temp and std.mem.find(u8, path, "tty-graphics-protocol") != null) {
            _ = linux.unlink(path_z.ptr);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (out.items.len < core.graphics.max_total_bytes) {
        const rc = linux.read(fd, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        out.appendSlice(gpa, buf[0..rc]) catch {
            out.deinit(gpa);
            return null;
        };
    }
    return out.toOwnedSlice(gpa) catch {
        out.deinit(gpa);
        return null;
    };
}

fn spawnDetached(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, prog: []const u8, argv_slice: []const []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = arena.allocSentinel(?[*:0]const u8, argv_slice.len, null) catch return;
    for (argv_slice, 0..) |a, i| {
        const az = arena.dupeSentinel(u8, a, 0) catch return;
        args[i] = az.ptr;
    }
    const vars = arena.allocSentinel(?[*:0]const u8, env.count(), null) catch return;
    for (vars, env.keys(), env.values()) |*v, k, x| {
        const s = std.mem.concat(arena, u8, &.{ k, "=", x, "\x00" }) catch return;
        v.* = s[0 .. s.len - 1 :0].ptr;
    }
    var paths: std.ArrayList([*:0]const u8) = .empty;
    if (std.fs.path.isAbsolute(prog)) {
        const pz = arena.dupeSentinel(u8, prog, 0) catch return;
        paths.append(arena, pz.ptr) catch return;
    } else {
        var it = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "/usr/bin:/bin", ':');
        while (it.next()) |dir| {
            const s = std.mem.concat(arena, u8, &.{ dir, "/", prog, "\x00" }) catch return;
            paths.append(arena, s[0 .. s.len - 1 :0].ptr) catch return;
        }
    }
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return;
    if (pid == 0) {
        const gpid = linux.fork();
        if (linux.errno(gpid) != .SUCCESS) linux.exit(1);
        if (gpid == 0) {
            _ = linux.setsid();
            const null_rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
            if (linux.errno(null_rc) == .SUCCESS) {
                const nfd: linux.fd_t = @intCast(null_rc);
                for (0..3) |fd| _ = linux.dup2(nfd, @intCast(fd));
                if (nfd > 2) _ = linux.close(nfd);
            }
            for (paths.items) |p| _ = linux.execve(p, args, vars);
            linux.exit(127);
        }
        linux.exit(0);
    }
    var status: i32 = 0;
    _ = linux.wait4(@intCast(pid), &status, 0, null);
}

pub const WaylandApp = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg_path: []const u8,
    cfg_arena: std.heap.ArenaAllocator,
    base_cfg: config.Config,
    env: *const std.process.Environ.Map,
    opts: Options,
    font_cache: FontCache,
    pipe_seq: u64 = 0,

    display: *c.wl_display,
    registry: *c.wl_registry,
    compositor: ?*c.wl_compositor = null,
    shm: ?*c.wl_shm = null,
    wm_base: ?*c.xdg_wm_base = null,
    seat: ?*c.wl_seat = null,
    decoration_mgr: ?*c.zxdg_decoration_manager_v1 = null,
    data_mgr: ?*c.wl_data_device_manager = null,
    data_dev: ?*c.wl_data_device = null,
    data_src: ?*c.wl_data_source = null,
    current_offer: ?*c.wl_data_offer = null,
    clipboard_text: std.ArrayList(u8) = .empty,

    // Primary selection
    prim_mgr: ?*c.zwp_primary_selection_device_manager_v1 = null,
    prim_dev: ?*c.zwp_primary_selection_device_v1 = null,
    prim_src: ?*c.zwp_primary_selection_source_v1 = null,
    prim_offer: ?*c.zwp_primary_selection_offer_v1 = null,
    primary_text: std.ArrayList(u8) = .empty,

    // Fractional scale + viewporter
    frac_mgr: ?*c.wp_fractional_scale_manager_v1 = null,
    viewporter: ?*c.wp_viewporter = null,

    // Background blur effect
    bg_effect_mgr: ?*c.ext_background_effect_manager_v1 = null,
    blur_supported: bool = false,

    // IME text-input-v3
    text_input_mgr: ?*c.zwp_text_input_manager_v3 = null,
    text_input: ?*c.zwp_text_input_v3 = null,
    ime_preedit: std.ArrayList(u8) = .empty,
    ime_pending_preedit: std.ArrayList(u8) = .empty,
    ime_pending_commit: std.ArrayList(u8) = .empty,

    // Pointer / keyboard
    keyboard: ?*c.wl_keyboard = null,
    pointer: ?*c.wl_pointer = null,
    cursor_theme: ?*c.wl_cursor_theme = null,
    cursor_surface: ?*c.wl_surface = null,
    cursor_text: ?*c.wl_cursor = null,
    cursor_hand: ?*c.wl_cursor = null,
    pointer_is_hand: bool = false,
    xkb_ctx: *c.xkb_context,
    xkb_keymap: ?*c.xkb_keymap = null,
    xkb_state: ?*c.xkb_state = null,
    kb_mods: input.Mods = .{},
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,
    repeat_fd: linux.fd_t = -1,
    repeat_key: ?input.Key = null,
    repeat_cp: ?u21 = null,

    focused_win: ?*Window = null,
    pointer_win: ?*Window = null,
    pointer_px_logical: [2]i32 = .{ 0, 0 },
    pointer_serial: u32 = 0,
    seat_serial: u32 = 0,
    axis_accum: f64 = 0,

    // Event loop + IPC
    epfd: linux.fd_t,
    server_fd: linux.fd_t = -1,
    socket_path: ?[]u8 = null,
    windows: std.ArrayList(*Window) = .empty,
    running: bool = true,

    pub const Pane = struct {
        id: mux.PaneId,
        win: *Window,
        gpa: std.mem.Allocator,
        state: appmod.State,
        pty: Pty,
        rect: mux.Rect = .{ .x = 0, .y = 0, .w = 640, .h = 384 },
        mutex: std.Io.Mutex = .init,
        reader_thread: ?std.Thread = null,
        pty_closed: std.atomic.Value(bool) = .init(false),
        dirty: std.atomic.Value(bool) = .init(false),
        ui_waiting: std.atomic.Value(bool) = .init(false),
        wake_fd: linux.fd_t,
        stop_fd: linux.fd_t,
        client_fd: linux.fd_t = -1,

        fn lock(p: *Pane) void {
            p.ui_waiting.store(true, .release);
            p.mutex.lockUncancelable(std.Options.debug_io);
            p.ui_waiting.store(false, .release);
        }

        fn unlock(p: *Pane) void {
            p.mutex.unlock(std.Options.debug_io);
        }

        fn readerMain(p: *Pane) void {
            const buf = p.gpa.alloc(u8, 128 << 10) catch return;
            defer p.gpa.free(buf);
            while (p.pty.readOrStop(buf, p.stop_fd)) |data| {
                var i: usize = 0;
                while (i < data.len) {
                    while (p.ui_waiting.load(.acquire)) std.atomic.spinLoopHint();
                    p.mutex.lockUncancelable(std.Options.debug_io);
                    const end = @min(i + (64 << 10), data.len);
                    p.state.feed(data[i..end]);
                    if (p.state.term.reply.items.len > 0) {
                        p.pty.write(p.state.term.reply.items);
                        p.state.term.reply.clearRetainingCapacity();
                    }
                    p.mutex.unlock(std.Options.debug_io);
                    i = end;
                }
                if (!p.dirty.swap(true, .acq_rel)) {
                    const one: u64 = 1;
                    _ = linux.write(p.wake_fd, std.mem.asBytes(&one).ptr, 8);
                }
            }
            p.pty_closed.store(true, .release);
            const one: u64 = 1;
            _ = linux.write(p.wake_fd, std.mem.asBytes(&one).ptr, 8);
        }

        fn cellAt(p: *const Pane, font: *const Font, phys_x: i32, phys_y: i32) [2]usize {
            const col = @divFloor(phys_x - p.rect.x - p.state.cfg.pad_x, @as(i32, @intCast(font.cell_w)));
            const line = @divFloor(phys_y - p.rect.y - p.state.cfg.pad_y, @as(i32, @intCast(font.cell_h)));
            return .{
                @intCast(std.math.clamp(col, 0, @as(i32, @intCast(p.state.term.main.cols - 1)))),
                @intCast(std.math.clamp(line, 0, @as(i32, @intCast(p.state.term.main.lines - 1)))),
            };
        }

        fn updateGeom(p: *Pane, r: mux.Rect, font: *const Font) void {
            p.rect = r;
            const pad_x: u32 = @intCast(@max(0, p.state.cfg.pad_x * 2));
            const pad_y: u32 = @intCast(@max(0, p.state.cfg.pad_y * 2));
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
            p.unlock();
            if (changed) p.pty.resize(cols, lines);
        }

        fn destroy(p: *Pane) void {
            epollDel(p.win.app.epfd, p.wake_fd);
            // Signal readerMain to exit FIRST so the last PTY master fd closes cleanly in pty.close().
            const one: u64 = 1;
            _ = linux.write(p.stop_fd, std.mem.asBytes(&one).ptr, 8);
            if (p.reader_thread) |th| th.join();
            const exit_code = p.pty.close();
            if (p.client_fd >= 0) server.sendExit(p.client_fd, exit_code);
            _ = linux.close(p.stop_fd);
            _ = linux.close(p.wake_fd);
            p.state.deinit();
            p.gpa.destroy(p);
        }
    };

    pub const Window = struct {
        app: *WaylandApp,
        gpa: std.mem.Allocator,
        cfg: config.Config,
        font: Font,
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

        scale_120: u32 = 120,
        logical_w: u32 = 640,
        logical_h: u32 = 384,
        opacity: f32 = 1.0,
        blur: bool = false,

        dirty: std.atomic.Value(bool) = .init(true),
        timer_lower: linux.fd_t,
        timer_upper: linux.fd_t,
        blink_fd: linux.fd_t,
        timer_upper_armed: bool = false,

        configured: bool = false,
        pending_w: u32 = 0,
        pending_h: u32 = 0,
        first_commit_done: bool = false,
        should_close: bool = false,
        fullscreen: bool = false,
        maximized: bool = false,

        fn findPane(w: *Window, id: mux.PaneId) ?*Pane {
            for (w.panes.items) |p| if (p.id == id) return p;
            return null;
        }

        fn activePane(w: *Window) *Pane {
            return w.findPane(w.workspace.activePane()) orelse w.panes.items[0];
        }

        fn tabBarH(w: *const Window) i32 {
            return switch (w.cfg.modules.mux.show_tab_bar) {
                .never => 0,
                .always, .auto => @intCast(w.font.cell_h + 6),
            };
        }

        fn splitGap(w: *const Window) i32 {
            return @max(0, w.cfg.modules.mux.split_gap);
        }

        fn physX(w: *const Window, lx: i32) i32 {
            return @intCast(@divTrunc(@as(i64, lx) * w.scale_120 + 60, 120));
        }

        fn physY(w: *const Window, ly: i32) i32 {
            return @intCast(@divTrunc(@as(i64, ly) * w.scale_120 + 60, 120));
        }

        fn physSize(w: *const Window, lw: u32, lh: u32) [2]u32 {
            const pw = @max(1, @as(u32, @intCast((@as(u64, lw) * w.scale_120 + 60) / 120)));
            const ph = @max(1, @as(u32, @intCast((@as(u64, lh) * w.scale_120 + 60) / 120)));
            return .{ pw, ph };
        }

        fn spawnPane(w: *Window, argv: []const []const u8, cwd: ?[]const u8, raw_env: ?[]const []const u8, client_fd: linux.fd_t, cols: usize, lines: usize) !*Pane {
            var pcfg = w.cfg;
            pcfg.cols = cols;
            pcfg.lines = lines;

            const pty = if (raw_env) |re|
                try Pty.spawnRawEnv(w.gpa, re, argv, cwd, cols, lines)
            else blk: {
                var extra: std.ArrayList([2][]const u8) = .empty;
                defer extra.deinit(w.gpa);
                try extra.append(w.gpa, .{ "TERM", "xterm-256color" });
                try extra.append(w.gpa, .{ "COLORTERM", "truecolor" });
                try extra.append(w.gpa, .{ "TERM_PROGRAM", "zterm" });
                if (w.app.socket_path) |sp| try extra.append(w.gpa, .{ "ZTERM_LISTEN_SOCKET", sp });
                for (pcfg.env) |e| try extra.append(w.gpa, e);
                break :blk try Pty.spawnWithEnv(w.gpa, w.app.env, extra.items, argv, cwd, cols, lines);
            };

            var state = try appmod.State.init(w.gpa, pcfg);
            state.term.cell_w = w.font.cell_w;
            state.term.cell_h = w.font.cell_h;
            state.term.graphics.cell_w = w.font.cell_w;
            state.term.graphics.cell_h = w.font.cell_h;
            state.term.graphics.file_loader = kittyFileLoader;

            const pid = w.next_pane_id;
            w.next_pane_id += 1;
            const p = try w.gpa.create(Pane);
            p.* = .{
                .id = pid,
                .win = w,
                .gpa = w.gpa,
                .state = state,
                .pty = pty,
                .wake_fd = try createEventFd(),
                .stop_fd = try createEventFd(),
                .client_fd = client_fd,
            };
            epollAdd(w.app.epfd, p.wake_fd);
            p.reader_thread = try std.Thread.spawn(.{}, Pane.readerMain, .{p});
            try w.panes.append(w.gpa, p);
            return p;
        }

        fn relayout(w: *Window) void {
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

        fn updateSurfaceOpacity(w: *Window) void {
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

        fn scheduleRender(w: *Window) void {
            w.dirty.store(true, .release);
            const lo: u64 = @as(u64, w.cfg.modules.renderer.frame_coalesce_lower_us) * 1000;
            const hi: u64 = @as(u64, w.cfg.modules.renderer.frame_coalesce_upper_us) * 1000;
            setTimerNs(w.timer_lower, @max(1000, lo), 0);
            if (!w.timer_upper_armed) {
                w.timer_upper_armed = true;
                setTimerNs(w.timer_upper, @max(1000, hi), 0);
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
                w.draw_images.append(w.gpa, .{
                    .id = img.id ^ (@as(u32, p.id) << 24),
                    .gen = img.gen,
                    .dst_x = rect.x + p.state.cfg.pad_x + @as(i32, @intCast(pl.col)) * cw,
                    .dst_y = rect.y + p.state.cfg.pad_y + row_off * ch,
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
                }) catch return;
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
            if (ev.notification and w.cfg.modules.notifications.enabled) {
                const is_focused = w.app.focused_win == w and p.state.focused;
                if (!w.cfg.modules.notifications.only_unfocused or !is_focused) {
                    w.app.sendNotification(p.state.term.notification.title.items, p.state.term.notification.body.items, p.state.term.notification.urgency);
                }
            }
            if (ev.cmd_started or ev.cmd_finished) {
                if (p.state.pollCommandTiming(nowMs(), ev.cmd_started, ev.cmd_finished)) |msg| {
                    w.app.sendNotification(msg[0], msg[1], 1);
                }
            }
        }

        fn renderNow(w: *Window) void {
            if (!w.configured or w.frame_cb != null) return;
            disarmTimer(w.timer_lower);
            disarmTimer(w.timer_upper);
            w.timer_upper_armed = false;
            w.dirty.store(false, .release);

            const gw: i32 = @intCast(w.renderer.gpu.getWidth());
            const gh: i32 = @intCast(w.renderer.gpu.getHeight());
            const vp: mux.Rect = .{ .x = 0, .y = 0, .w = gw, .h = gh };
            w.workspace.layout(vp, w.tabBarH(), w.splitGap(), &w.pane_rects) catch return;
            if (w.pane_rects.items.len == 0) return;

            w.draw_images.clearRetainingCapacity();
            const preedit: ?[]const u8 = if (w.cfg.modules.ime.enabled and w.app.ime_preedit.items.len > 0) w.app.ime_preedit.items else null;
            const single = w.workspace.tabs.items.len == 1 and w.pane_rects.items.len == 1;
            var bg = w.cfg.colors.bg;

            if (single) {
                const p = w.findPane(w.pane_rects.items[0].id) orelse return;
                p.dirty.store(false, .release);
                p.lock();
                if (p.state.syncWait(nowMs())) {
                    p.unlock();
                    setTimerNs(w.timer_lower, 2_000_000, 0);
                    return;
                }
                w.handlePaneEvents(p, true);
                bg = p.state.term.colors.bg;
                var fr = p.state.frame(p.state.cfg.pad_x, p.state.cfg.pad_y);
                fr.preedit = preedit;
                const built = w.renderer.build(&p.state.term, &w.font, fr);
                w.collectPaneImages(p, w.pane_rects.items[0].rect, fr.offset);
                // Update IME cursor rect
                if (w.app.focused_win == w) if (w.app.text_input) |ti| {
                    const cx = @divTrunc(@as(i32, @intCast(p.state.term.cur.pos.x * w.font.cell_w)) * 120, @as(i32, @intCast(w.scale_120)));
                    const cy = @divTrunc(@as(i32, @intCast(p.state.term.cur.pos.y * w.font.cell_h)) * 120, @as(i32, @intCast(w.scale_120)));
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
                    p.dirty.store(false, .release);
                    p.lock();
                    w.handlePaneEvents(p, pr.focused);
                    if (pr.focused) bg = p.state.term.colors.bg;
                    var fr = p.state.frame(pr.rect.x + p.state.cfg.pad_x, pr.rect.y + p.state.cfg.pad_y);
                    fr.focused = fr.focused and pr.focused;
                    if (pr.focused) fr.preedit = preedit;
                    w.renderer.addPane(&p.state.term, &w.font, fr, pr.rect.x, pr.rect.y, pr.rect.w, pr.rect.h, multi_pane) catch {};
                    w.collectPaneImages(p, pr.rect, fr.offset);
                    p.unlock();
                }
                if (w.workspace.tabs.items.len > 1) {
                    w.tab_infos.clearRetainingCapacity();
                    for (w.workspace.tabs.items, 0..) |tab, ti| {
                        const tp = w.findPane(tab.active_pane);
                        const title = if (tp) |p|
                            (if (p.state.term.title.items.len > 0) p.state.term.title.items else "shell")
                        else
                            "shell";
                        w.tab_infos.append(w.gpa, .{
                            .title = title,
                            .active = ti == w.workspace.active_tab,
                            .zoomed = tab.zoomed,
                        }) catch {};
                    }
                    w.renderer.addTabBar(&w.font, w.tab_infos.items, gw, w.tabBarH(), w.cfg.colors) catch {};
                }
            }

            if (w.renderer.atlas_full) {
                w.renderer.clearAtlas();
                w.scheduleRender();
                return;
            }

            w.renderer.gpu.presentWithImages(bg, w.renderer.back.items, w.renderer.front.items, w.draw_images.items) catch return;

            if (w.renderer.gpu.isEgl()) {
                // EGL swaps & commits automatically.
                return;
            }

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
        }

        fn applyResize(w: *Window, lw: u32, lh: u32) void {
            if (lw == 0 or lh == 0) return;
            w.logical_w = lw;
            w.logical_h = lh;
            const ps = w.physSize(lw, lh);
            w.renderer.gpu.resize(ps[0], ps[1]) catch return;
            w.updateSurfaceOpacity();
            w.relayout();
        }

        fn reloadFontForScale(w: *Window, pt_size: f32) void {
            const clamped = std.math.clamp(pt_size, 6.0, 96.0);
            const scale = if (w.cfg.modules.fractional_scale.enabled) @as(f32, @floatFromInt(w.scale_120)) / 120.0 else 1.0;
            if (Font.acquireEx(&w.app.font_cache, w.cfg.font_family, clamped * 96.0 / 72.0 * scale, w.cfg.modules.ligatures.enabled, w.cfg.modules.color_emoji.enabled)) |nf| {
                w.font.deinit();
                w.font = nf;
                w.activePane().state.font_size = clamped;
                w.renderer.clearAtlas();
                w.relayout();
            } else |_| {}
        }

        fn newTab(w: *Window, argv: ?[]const []const u8) void {
            const cmd = argv orelse w.cfg.shell;
            const ap = w.activePane();
            const p = w.spawnPane(cmd, w.cfg.cwd, null, -1, ap.state.term.main.cols, ap.state.term.main.lines) catch return;
            w.workspace.newTab(p.id) catch return;
            w.relayout();
        }

        fn splitPane(w: *Window, dir: mux.SplitDir) void {
            const ap = w.activePane();
            const cols = if (dir == .horizontal) @max(2, ap.state.term.main.cols / 2) else ap.state.term.main.cols;
            const lines = if (dir == .vertical) @max(1, ap.state.term.main.lines / 2) else ap.state.term.main.lines;
            const p = w.spawnPane(w.cfg.shell, w.cfg.cwd, null, -1, cols, lines) catch return;
            w.workspace.split(dir, p.id) catch return;
            w.relayout();
        }

        fn closePane(w: *Window, p: *Pane) void {
            const next = w.workspace.closePane(p.id);
            for (w.panes.items, 0..) |item, idx| {
                if (item == p) {
                    _ = w.panes.swapRemove(idx);
                    break;
                }
            }
            p.destroy();
            if (next == null) {
                w.should_close = true;
            } else {
                w.relayout();
            }
        }

        fn pipeText(w: *Window, text: []const u8) void {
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

        fn applyEffects(w: *Window, p: *Pane, fx: *appmod.Effects) void {
            if (fx.write_len > 0) p.pty.write(fx.writeSlice());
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
                if (ok) p.pty.write(out.items);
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
            if (fx.reload_config) w.app.reloadConfig();
            if (fx.new_tab) w.newTab(null);
            if (fx.close_pane) w.closePane(p);
            if (fx.next_tab) {
                w.workspace.nextTab();
                w.relayout();
            }
            if (fx.prev_tab) {
                w.workspace.prevTab();
                w.relayout();
            }
            if (fx.split_horizontal) w.splitPane(.horizontal);
            if (fx.split_vertical) w.splitPane(.vertical);
            if (fx.focus_pane) |dir| {
                const vp: mux.Rect = .{ .x = 0, .y = 0, .w = @intCast(w.renderer.gpu.getWidth()), .h = @intCast(w.renderer.gpu.getHeight()) };
                if (w.workspace.focusDir(dir, vp, w.tabBarH(), 2) != null) w.scheduleRender();
            }
            if (fx.toggle_pane_zoom) {
                w.workspace.toggleZoom();
                w.relayout();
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
                _ = w.app.createWindow(w.cfg.shell, w.cfg.cwd, null, -1) catch {};
            }
            if (fx.openUrl()) |uri| w.app.openLink(uri);
            if (fx.openPath()) |fp| w.app.openPath(fp);
            if (fx.quit) w.should_close = true;
            if (fx.redraw) w.scheduleRender();
        }

        fn destroy(w: *Window) void {
            const epfd = w.app.epfd;
            epollDel(epfd, w.timer_lower);
            epollDel(epfd, w.timer_upper);
            epollDel(epfd, w.blink_fd);
            // Tear down Wayland surface first so Super+Q closes the window visually in <1 ms.
            if (w.frame_cb) |cb| c.wl_callback_destroy(cb);
            if (w.bg_effect) |be| c.ext_background_effect_surface_v1_destroy(be);
            if (w.frac_scale) |fs| c.wp_fractional_scale_v1_destroy(fs);
            if (w.viewport) |vp| c.wp_viewport_destroy(vp);
            if (w.decoration) |d| c.zxdg_toplevel_decoration_v1_destroy(d);
            c.xdg_toplevel_destroy(w.toplevel);
            c.xdg_surface_destroy(w.xdg_surface);
            c.wl_surface_destroy(w.surface);
            _ = c.wl_display_flush(w.app.display);
            for (w.panes.items) |p| p.destroy();
            w.panes.deinit(w.gpa);
            w.draw_images.deinit(w.gpa);
            w.pane_rects.deinit(w.gpa);
            w.tab_infos.deinit(w.gpa);
            w.workspace.deinit();
            _ = linux.close(w.timer_lower);
            _ = linux.close(w.timer_upper);
            _ = linux.close(w.blink_fd);
            w.renderer.gpu.deinit();
            w.renderer.deinit();
            w.font.deinit();
            w.gpa.destroy(w);
        }
    };

    pub fn init(gpa: std.mem.Allocator, cfg: config.Config, cfg_path: []const u8, io: std.Io, env: *const std.process.Environ.Map, opts: Options) !*WaylandApp {
        const display = c.wl_display_connect(null) orelse return error.WaylandConnect;
        errdefer c.wl_display_disconnect(display);
        const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
        const xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContext;

        const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (linux.errno(ep_rc) != .SUCCESS) return error.Epoll;
        const epfd: linux.fd_t = @intCast(ep_rc);

        const app = try gpa.create(WaylandApp);
        var fc = try FontCache.init(gpa);
        fc.enabled = cfg.modules.font_cache.enabled;
        fc.max_idle_fonts = cfg.modules.font_cache.max_idle_fonts;
        fc.max_cached_glyphs = cfg.modules.font_cache.max_cached_glyphs;
        app.* = .{
            .gpa = gpa,
            .io = io,
            .cfg_path = cfg_path,
            .cfg_arena = std.heap.ArenaAllocator.init(gpa),
            .base_cfg = cfg,
            .env = env,
            .opts = opts,
            .font_cache = fc,
            .display = display,
            .registry = registry,
            .xkb_ctx = xkb_ctx,
            .epfd = epfd,
            .repeat_fd = try createTimerFd(),
        };
        _ = c.wl_registry_add_listener(registry, &registry_listener, app);
        _ = c.wl_display_roundtrip(display);
        if (app.compositor == null or app.shm == null or app.wm_base == null) return error.MissingGlobals;
        if (app.data_mgr) |dm| if (app.seat) |seat| {
            app.data_dev = c.wl_data_device_manager_get_data_device(dm, seat);
            if (app.data_dev) |dd| _ = c.wl_data_device_add_listener(dd, &data_device_listener, app);
        };
        if (cfg.modules.primary_selection.enabled) if (app.prim_mgr) |pm| if (app.seat) |seat| {
            app.prim_dev = c.zwp_primary_selection_device_manager_v1_get_device(pm, seat);
            if (app.prim_dev) |pd| _ = c.zwp_primary_selection_device_v1_add_listener(pd, &prim_device_listener, app);
        };
        if (cfg.modules.ime.enabled) if (app.text_input_mgr) |tm| if (app.seat) |seat| {
            app.text_input = c.zwp_text_input_manager_v3_get_text_input(tm, seat);
            if (app.text_input) |ti| _ = c.zwp_text_input_v3_add_listener(ti, &text_input_listener, app);
        };
        app.cursor_theme = c.wl_cursor_theme_load(null, 24, app.shm.?);
        if (app.cursor_theme) |ct| {
            app.cursor_text = c.wl_cursor_theme_get_cursor(ct, "xterm") orelse c.wl_cursor_theme_get_cursor(ct, "left_ptr");
            app.cursor_hand = c.wl_cursor_theme_get_cursor(ct, "hand2") orelse c.wl_cursor_theme_get_cursor(ct, "pointer") orelse app.cursor_text;
        }
        app.cursor_surface = c.wl_compositor_create_surface(app.compositor.?);

        epollAdd(epfd, c.wl_display_get_fd(display));
        epollAdd(epfd, app.repeat_fd);

        // Listen on an IPC socket when enabled (always in --server mode; standalone gated by standalone_socket).
        const want_sock = opts.server_mode or (cfg.modules.ipc.enabled and cfg.modules.ipc.standalone_socket);
        if (want_sock) {
            const sp = if (opts.socket_path) |s|
                try gpa.dupe(u8, s)
            else if (opts.server_mode)
                try server.defaultSocketPath(gpa, env)
            else
                try server.defaultPidSocketPath(gpa, env);
            if (server.listen(sp)) |sfd| {
                app.socket_path = sp;
                app.server_fd = sfd;
                epollAdd(epfd, sfd);
            } else |_| {
                gpa.free(sp);
                if (opts.server_mode) return error.Listen;
            }
        }
        return app;
    }

    pub fn deinit(app: *WaylandApp) void {
        for (app.windows.items) |w| w.destroy();
        app.windows.deinit(app.gpa);
        if (app.server_fd >= 0) _ = linux.close(app.server_fd);
        if (app.socket_path) |sp| {
            if (app.gpa.dupeSentinel(u8, sp, 0) catch null) |spz| {
                defer app.gpa.free(spz);
                _ = linux.unlink(spz.ptr);
            }
            app.gpa.free(sp);
        }
        if (app.repeat_fd >= 0) _ = linux.close(app.repeat_fd);
        _ = linux.close(app.epfd);
        app.clipboard_text.deinit(app.gpa);
        app.primary_text.deinit(app.gpa);
        app.ime_preedit.deinit(app.gpa);
        app.ime_pending_preedit.deinit(app.gpa);
        app.ime_pending_commit.deinit(app.gpa);
        if (app.data_src) |ds| c.wl_data_source_destroy(ds);
        if (app.current_offer) |o| c.wl_data_offer_destroy(o);
        if (app.data_dev) |dd| c.wl_data_device_destroy(dd);
        if (app.data_mgr) |dm| c.wl_data_device_manager_destroy(dm);
        if (app.prim_src) |ps| c.zwp_primary_selection_source_v1_destroy(ps);
        if (app.prim_offer) |po| c.zwp_primary_selection_offer_v1_destroy(po);
        if (app.prim_dev) |pd| c.zwp_primary_selection_device_v1_destroy(pd);
        if (app.prim_mgr) |pm| c.zwp_primary_selection_device_manager_v1_destroy(pm);
        if (app.text_input) |ti| c.zwp_text_input_v3_destroy(ti);
        if (app.text_input_mgr) |tm| c.zwp_text_input_manager_v3_destroy(tm);
        if (app.bg_effect_mgr) |bm| c.ext_background_effect_manager_v1_destroy(bm);
        if (app.frac_mgr) |fm| c.wp_fractional_scale_manager_v1_destroy(fm);
        if (app.viewporter) |vp| c.wp_viewporter_destroy(vp);
        if (app.cursor_surface) |cs| c.wl_surface_destroy(cs);
        if (app.cursor_theme) |ct| c.wl_cursor_theme_destroy(ct);
        if (app.pointer) |p| c.wl_pointer_destroy(p);
        if (app.keyboard) |k| c.wl_keyboard_destroy(k);
        if (app.xkb_state) |xs| c.xkb_state_unref(xs);
        if (app.xkb_keymap) |xk| c.xkb_keymap_unref(xk);
        c.xkb_context_unref(app.xkb_ctx);
        if (app.decoration_mgr) |dm| c.zxdg_decoration_manager_v1_destroy(dm);
        if (app.seat) |s| c.wl_seat_destroy(s);
        if (app.wm_base) |wm| c.xdg_wm_base_destroy(wm);
        if (app.shm) |s| c.wl_shm_destroy(s);
        if (app.compositor) |comp| c.wl_compositor_destroy(comp);
        c.wl_registry_destroy(app.registry);
        c.wl_display_disconnect(app.display);
        app.font_cache.deinit();
        app.cfg_arena.deinit();
        app.gpa.destroy(app);
    }

    pub fn createWindow(app: *WaylandApp, argv: []const []const u8, cwd: ?[]const u8, raw_env: ?[]const []const u8, client_fd: linux.fd_t) !*Window {
        var cfg = app.base_cfg;
        if (app.opts.cols) |v| cfg.cols = v;
        if (app.opts.lines) |v| cfg.lines = v;
        if (app.opts.history) |v| cfg.history = v;

        const font = try Font.acquireEx(&app.font_cache, cfg.font_family, cfg.font_size * 96.0 / 72.0, cfg.modules.ligatures.enabled, cfg.modules.color_emoji.enabled);
        const width: u32 = @intCast(cfg.cols * font.cell_w + @as(usize, @intCast(@max(0, cfg.pad_x * 2))));
        const height: u32 = @intCast(cfg.lines * font.cell_h + @as(usize, @intCast(@max(0, cfg.pad_y * 2))));

        const surface = c.wl_compositor_create_surface(app.compositor.?) orelse return error.Surface;
        const xdg_surface = c.xdg_wm_base_get_xdg_surface(app.wm_base.?, surface) orelse return error.XdgSurface;
        const toplevel = c.xdg_surface_get_toplevel(xdg_surface) orelse return error.Toplevel;

        const gpu = try LinuxGpu.init(app.gpa, cfg.renderer, app.display, surface, app.shm.?, width, height, app.opts.log_render_timer);

        const w = try app.gpa.create(Window);
        w.* = .{
            .app = app,
            .gpa = app.gpa,
            .cfg = cfg,
            .font = font,
            .renderer = .{ .gpa = app.gpa, .gpu = gpu },
            .surface = surface,
            .xdg_surface = xdg_surface,
            .toplevel = toplevel,
            .workspace = try mux.Workspace.init(app.gpa, 1),
            .logical_w = width,
            .logical_h = height,
            .opacity = cfg.opacity,
            .blur = cfg.blur,
            .timer_lower = try createTimerFd(),
            .timer_upper = try createTimerFd(),
            .blink_fd = try createTimerFd(),
        };

        const p = try w.spawnPane(argv, cwd, raw_env, client_fd, cfg.cols, cfg.lines);
        w.workspace.tabs.items[0].root.leaf = p.id;
        w.workspace.tabs.items[0].active_pane = p.id;
        p.rect = .{ .x = 0, .y = 0, .w = @intCast(width), .h = @intCast(height) };

        if (cfg.modules.fractional_scale.enabled) {
            if (app.frac_mgr) |fm| {
                w.frac_scale = c.wp_fractional_scale_manager_v1_get_fractional_scale(fm, surface);
                if (w.frac_scale) |fs| _ = c.wp_fractional_scale_v1_add_listener(fs, &frac_scale_listener, w);
            }
            if (app.viewporter) |vp_mgr| {
                w.viewport = c.wp_viewporter_get_viewport(vp_mgr, surface);
            }
        }

        const title_z = try app.gpa.dupeSentinel(u8, cfg.title, 0);
        defer app.gpa.free(title_z);

        _ = c.xdg_surface_add_listener(xdg_surface, &xdg_surface_listener, w);
        _ = c.xdg_toplevel_add_listener(toplevel, &xdg_toplevel_listener, w);
        c.xdg_toplevel_set_app_id(toplevel, "zterm");
        c.xdg_toplevel_set_title(toplevel, title_z.ptr);
        if (app.decoration_mgr) |dm| {
            w.decoration = c.zxdg_decoration_manager_v1_get_toplevel_decoration(dm, toplevel);
            if (w.decoration) |d| c.zxdg_toplevel_decoration_v1_set_mode(d, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
        }
        if (cfg.start_maximized) c.xdg_toplevel_set_maximized(toplevel);
        if (cfg.start_fullscreen) c.xdg_toplevel_set_fullscreen(toplevel, null);
        w.updateSurfaceOpacity();
        c.wl_surface_commit(surface);

        epollAdd(app.epfd, w.timer_lower);
        epollAdd(app.epfd, w.timer_upper);
        epollAdd(app.epfd, w.blink_fd);
        if (cfg.cursor.blink) {
            const iv = @as(u64, cfg.blink_interval) * 1_000_000;
            setTimerNs(w.blink_fd, iv, iv);
        }

        try app.windows.append(app.gpa, w);
        if (app.focused_win == null) app.focused_win = w;
        return w;
    }

    fn reloadConfig(app: *WaylandApp) void {
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        const sys: config.System = .{ .io = app.io, .env = app.env };
        const cfg = config.load(arena.allocator(), sys, app.cfg_path) catch {
            arena.deinit();
            return;
        };
        const old = app.cfg_arena;
        app.cfg_arena = arena;
        app.base_cfg = cfg;
        for (app.windows.items) |w| {
            w.cfg = cfg;
            w.opacity = cfg.opacity;
            w.blur = cfg.blur;
            w.updateSurfaceOpacity();
            for (w.panes.items) |p| {
                p.lock();
                p.state.cfg = cfg;
                p.state.dark_palette = cfg.colors;
                p.state.light_palette = cfg.colors_light orelse core.palette.lightDefault();
                p.state.setTheme(cfg.theme == .dark, null);
                p.unlock();
            }
            w.reloadFontForScale(cfg.font_size);
        }
        old.deinit();
    }

    fn setPointerShape(app: *WaylandApp, hand: bool, force: bool) void {
        if (!force and app.pointer_is_hand == hand) return;
        const ptr = app.pointer orelse return;
        const cur = (if (hand) app.cursor_hand else app.cursor_text) orelse return;
        const cs = app.cursor_surface orelse return;
        const img = cur.*.images[0];
        c.wl_pointer_set_cursor(ptr, app.pointer_serial, cs, @intCast(img.*.hotspot_x), @intCast(img.*.hotspot_y));
        c.wl_surface_attach(cs, c.wl_cursor_image_get_buffer(img), 0, 0);
        c.wl_surface_damage_buffer(cs, 0, 0, @intCast(img.*.width), @intCast(img.*.height));
        c.wl_surface_commit(cs);
        app.pointer_is_hand = hand;
    }

    fn openLink(app: *WaylandApp, uri: []const u8) void {
        if (!core.url.isAllowedScheme(uri)) return;
        spawnDetached(app.gpa, app.env, "xdg-open", &.{ "xdg-open", uri });
    }

    fn openPath(app: *WaylandApp, raw: []const u8) void {
        // Strip trailing :line[:col] when passing to xdg-open.
        var path = raw;
        if (std.mem.findScalar(u8, path, ':')) |ci| {
            if (ci + 1 < path.len and std.ascii.isDigit(path[ci + 1])) path = path[0..ci];
        }
        spawnDetached(app.gpa, app.env, "xdg-open", &.{ "xdg-open", path });
    }

    fn sendNotification(app: *WaylandApp, title: []const u8, body: []const u8, urgency: u8) void {
        const u_str = switch (urgency) {
            0 => "low",
            2 => "critical",
            else => "normal",
        };
        const t_str = if (title.len > 0) title else "zterm";
        spawnDetached(app.gpa, app.env, "notify-send", &.{ "notify-send", "-a", "zterm", "-u", u_str, "--", t_str, body });
    }

    fn setClipboard(app: *WaylandApp, text: []const u8) void {
        app.clipboard_text.clearRetainingCapacity();
        app.clipboard_text.appendSlice(app.gpa, text) catch return;
        const dm = app.data_mgr orelse return;
        const dd = app.data_dev orelse return;
        if (app.data_src) |old| c.wl_data_source_destroy(old);
        const src = c.wl_data_device_manager_create_data_source(dm) orelse return;
        _ = c.wl_data_source_add_listener(src, &data_source_listener, app);
        c.wl_data_source_offer(src, "text/plain;charset=utf-8");
        c.wl_data_source_offer(src, "text/plain");
        c.wl_data_device_set_selection(dd, src, app.seat_serial);
        app.data_src = src;
    }

    fn setPrimary(app: *WaylandApp, text: []const u8) void {
        app.primary_text.clearRetainingCapacity();
        app.primary_text.appendSlice(app.gpa, text) catch return;
        const pm = app.prim_mgr orelse return;
        const pd = app.prim_dev orelse return;
        if (app.prim_src) |old| c.zwp_primary_selection_source_v1_destroy(old);
        const src = c.zwp_primary_selection_device_manager_v1_create_source(pm) orelse return;
        _ = c.zwp_primary_selection_source_v1_add_listener(src, &prim_source_listener, app);
        c.zwp_primary_selection_source_v1_offer(src, "text/plain;charset=utf-8");
        c.zwp_primary_selection_source_v1_offer(src, "text/plain");
        c.zwp_primary_selection_device_v1_set_selection(pd, src, app.seat_serial);
        app.prim_src = src;
    }

    fn requestPaste(app: *WaylandApp, w: *Window, p: *Pane, use_primary: bool) void {
        var fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return;
        if (use_primary and app.prim_offer != null) {
            c.zwp_primary_selection_offer_v1_receive(app.prim_offer.?, "text/plain;charset=utf-8", fds[1]);
        } else if (app.current_offer != null) {
            c.wl_data_offer_receive(app.current_offer.?, "text/plain;charset=utf-8", fds[1]);
        } else {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
            return;
        }
        _ = linux.close(fds[1]);
        _ = c.wl_display_flush(app.display);

        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(app.gpa);
        var buf: [4096]u8 = undefined;
        while (true) {
            const rc = linux.read(fds[0], &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            text.appendSlice(app.gpa, buf[0..rc]) catch break;
        }
        _ = linux.close(fds[0]);
        if (text.items.len == 0) return;

        p.lock();
        const safe = p.state.submitPaste(text.items);
        const bracketed = p.state.term.modes.bracketed_paste;
        if (safe) p.state.resetToBottom();
        p.unlock();
        if (!safe) {
            w.scheduleRender();
            return;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(w.gpa);
        appmod.State.formatPaste(w.gpa, text.items, bracketed, &out) catch return;
        p.pty.write(out.items);
        w.scheduleRender();
    }

    fn handleMsg(app: *WaylandApp, fd: linux.fd_t, argv: []const []const u8) void {
        if (argv.len == 0) return server.sendMsgReply(fd, false, "missing command");
        const cmd = argv[0];
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(app.gpa);

        if (std.mem.eql(u8, cmd, "ls")) {
            for (app.windows.items, 0..) |w, wi| {
                const ap = w.activePane();
                const line = std.fmt.allocPrint(app.gpa, "win {d}: tabs={d} active_tab={d} panes={d} active_pane={d} title={s}\n", .{
                    wi, w.workspace.tabs.items.len, w.workspace.active_tab, w.panes.items.len, ap.id, ap.state.term.title.items,
                }) catch break;
                defer app.gpa.free(line);
                out.appendSlice(app.gpa, line) catch {};
            }
            return server.sendMsgReply(fd, true, out.items);
        } else if (std.mem.eql(u8, cmd, "new-window")) {
            var rest = if (argv.len > 1) argv[1..] else &.{};
            if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];
            const wargv: []const []const u8 = if (rest.len > 0) rest else app.base_cfg.shell;
            _ = app.createWindow(wargv, app.base_cfg.cwd, null, -1) catch return server.sendMsgReply(fd, false, "spawn failed");
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "reload-config")) {
            app.reloadConfig();
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "notify")) {
            const title = if (argv.len > 1) argv[1] else "zterm";
            const body = if (argv.len > 2) argv[2] else "";
            app.sendNotification(title, body, 1);
            return server.sendMsgReply(fd, true, "ok");
        }

        const w = app.focused_win orelse (if (app.windows.items.len > 0) app.windows.items[0] else return server.sendMsgReply(fd, false, "no window"));
        const p = w.activePane();

        if (std.mem.eql(u8, cmd, "new-tab")) {
            var rest = if (argv.len > 1) argv[1..] else &.{};
            if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];
            w.newTab(if (rest.len > 0) rest else null);
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "split")) {
            const dir: mux.SplitDir = if (argv.len > 1 and std.mem.eql(u8, argv[1], "vertical")) .vertical else .horizontal;
            w.splitPane(dir);
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "close-pane")) {
            w.closePane(p);
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "set-theme")) {
            const want_dark = !(argv.len > 1 and std.mem.eql(u8, argv[1], "light"));
            var tfx: appmod.Effects = .{};
            p.lock();
            p.state.setTheme(want_dark, &tfx);
            p.unlock();
            if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
            w.scheduleRender();
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "set-font-size")) {
            if (argv.len < 2) return server.sendMsgReply(fd, false, "usage: set-font-size <pt>");
            const sz = std.fmt.parseFloat(f32, argv[1]) catch return server.sendMsgReply(fd, false, "bad float");
            w.reloadFontForScale(sz);
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "set-opacity")) {
            if (argv.len < 2) return server.sendMsgReply(fd, false, "usage: set-opacity <0..1>");
            const op = std.fmt.parseFloat(f32, argv[1]) catch return server.sendMsgReply(fd, false, "bad float");
            w.opacity = std.math.clamp(op, 0.0, 1.0);
            w.updateSurfaceOpacity();
            w.scheduleRender();
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "send-text")) {
            if (argv.len < 2) return server.sendMsgReply(fd, false, "usage: send-text <text>");
            p.pty.write(argv[1]);
            w.scheduleRender();
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "get-text")) {
            p.lock();
            _ = p.state.extractScrollback(app.gpa, &out) catch {};
            p.unlock();
            return server.sendMsgReply(fd, true, out.items);
        } else if (std.mem.eql(u8, cmd, "modules")) {
            w.cfg.modules.formatStatus(app.gpa, &out) catch {};
            return server.sendMsgReply(fd, true, out.items);
        } else if (std.mem.eql(u8, cmd, "module")) {
            if (argv.len < 3) return server.sendMsgReply(fd, false, "usage: module <name> <on|off|toggle>");
            const st: config.modules.ToggleState = if (std.mem.eql(u8, argv[2], "on"))
                .on
            else if (std.mem.eql(u8, argv[2], "off"))
                .off
            else if (std.mem.eql(u8, argv[2], "toggle"))
                .toggle
            else
                return server.sendMsgReply(fd, false, "expected on|off|toggle");
            if (!w.cfg.modules.setEnabled(argv[1], st)) return server.sendMsgReply(fd, false, "unknown module");
            app.base_cfg.modules = w.cfg.modules;
            w.opacity = if (w.cfg.modules.appearance.enabled) w.cfg.modules.appearance.opacity else 1.0;
            w.blur = w.cfg.modules.appearance.enabled and w.cfg.modules.appearance.blur;
            w.updateSurfaceOpacity();
            for (w.panes.items) |pane| {
                pane.lock();
                pane.state.cfg.modules = w.cfg.modules;
                pane.state.syncModules();
                pane.unlock();
            }
            if (std.mem.eql(u8, argv[1], "ligatures") or std.mem.eql(u8, argv[1], "color_emoji") or std.mem.eql(u8, argv[1], "fractional_scale")) {
                w.reloadFontForScale(p.state.font_size);
            }
            w.renderer.cache_valid = false;
            w.scheduleRender();
            return server.sendMsgReply(fd, true, "ok");
        }
        server.sendMsgReply(fd, false, "unknown command");
    }

    fn acceptClient(app: *WaylandApp) void {
        while (server.accept(app.server_fd)) |cfd| {
            var req = server.recvRequest(app.gpa, cfd) catch {
                _ = linux.close(cfd);
                continue;
            };
            defer req.deinit(app.gpa);
            switch (req) {
                .spawn => |sp| {
                    var client_shell_buf: [1][]const u8 = undefined;
                    const argv: []const []const u8 = if (sp.argv.len > 0)
                        sp.argv
                    else if (!app.base_cfg.shell_explicit) blk: {
                        for (sp.env) |kv| {
                            if (std.mem.startsWith(u8, kv, "ZTERM_SHELL=") and kv.len > "ZTERM_SHELL=".len) {
                                client_shell_buf[0] = kv["ZTERM_SHELL=".len..];
                                break :blk client_shell_buf[0..1];
                            }
                        }
                        for (sp.env) |kv| {
                            if (std.mem.startsWith(u8, kv, "SHELL=") and kv.len > "SHELL=".len) {
                                client_shell_buf[0] = kv["SHELL=".len..];
                                break :blk client_shell_buf[0..1];
                            }
                        }
                        break :blk app.base_cfg.shell;
                    } else app.base_cfg.shell;
                    _ = app.createWindow(argv, sp.cwd, if (sp.env.len > 0) sp.env else null, cfd) catch {
                        server.sendExit(cfd, 1);
                    };
                },
                .msg => |m| app.handleMsg(cfd, m.argv),
            }
        }
    }

    fn dispatchKey(app: *WaylandApp, w: *Window, key: input.Key, text_cp: ?u21, kind: input.KeyEventKind) void {
        const p = w.activePane();
        var fx: appmod.Effects = .{};
        p.lock();
        const modal = p.state.search.active or p.state.vi_mode or p.state.palette.active or p.state.pending_paste_active or p.state.hints_active;
        p.state.keyEvent(key, text_cp, app.kb_mods, kind, &fx);
        if (fx.unhandled and !modal and kind != .release) {
            p.state.resetToBottom();
        }
        p.unlock();
        w.applyEffects(p, &fx);
        if (fx.unhandled and !modal and kind != .release) {
            if (text_cp) |cp| {
                var buf: [5]u8 = undefined;
                buf[0] = 0x1b;
                if (app.kb_mods.ctrl and cp < 128) {
                    const ch = std.ascii.toLower(@intCast(cp));
                    if (ch >= 'a' and ch <= 'z') {
                        const ctrl_b: u8 = ch - 'a' + 1;
                        if (app.kb_mods.alt) {
                            p.pty.write(&.{ 0x1b, ctrl_b });
                        } else {
                            p.pty.write(&.{ctrl_b});
                        }
                        w.scheduleRender();
                        return;
                    }
                }
                const n = std.unicode.utf8Encode(cp, buf[1..]) catch return;
                p.pty.write(if (app.kb_mods.alt) buf[0 .. n + 1] else buf[1 .. n + 1]);
                w.scheduleRender();
            }
        }
    }

    pub fn run(app: *WaylandApp) void {
        const wl_fd = c.wl_display_get_fd(app.display);
        var events: [64]linux.epoll_event = undefined;
        while (app.running) {
            // Reap closed panes and windows
            var wi: usize = 0;
            while (wi < app.windows.items.len) {
                const w = app.windows.items[wi];
                var pi: usize = 0;
                while (pi < w.panes.items.len) {
                    const p = w.panes.items[pi];
                    if (p.pty_closed.load(.acquire)) {
                        w.closePane(p);
                        continue;
                    }
                    pi += 1;
                }
                if (w.should_close or w.panes.items.len == 0) {
                    if (app.focused_win == w) app.focused_win = null;
                    if (app.pointer_win == w) app.pointer_win = null;
                    _ = app.windows.swapRemove(wi);
                    w.destroy();
                    continue;
                }
                wi += 1;
            }
            if (!app.opts.server_mode and app.windows.items.len == 0) break;

            while (c.wl_display_prepare_read(app.display) != 0) {
                _ = c.wl_display_dispatch_pending(app.display);
            }
            if (c.wl_display_flush(app.display) < 0) {
                c.wl_display_cancel_read(app.display);
                break;
            }

            const n_rc = linux.epoll_wait(app.epfd, &events, events.len, -1);
            const n: usize = if (linux.errno(n_rc) == .SUCCESS) @intCast(n_rc) else 0;
            var wl_ready = false;
            for (events[0..n]) |ev| {
                if (ev.data.fd == wl_fd) {
                    wl_ready = true;
                    break;
                }
            }
            if (wl_ready) {
                if (c.wl_display_read_events(app.display) < 0) break;
            } else {
                c.wl_display_cancel_read(app.display);
            }
            _ = c.wl_display_dispatch_pending(app.display);

            for (events[0..n]) |ev| {
                const fd = ev.data.fd;
                if (fd == wl_fd) continue;
                if (fd == app.server_fd) {
                    app.acceptClient();
                    continue;
                }
                if (fd == app.repeat_fd) {
                    drainFd(fd);
                    if (app.focused_win) |w| if (app.repeat_key) |k| {
                        app.dispatchKey(w, k, app.repeat_cp, .repeat);
                    };
                    continue;
                }
                for (app.windows.items) |w| {
                    if (fd == w.timer_lower or fd == w.timer_upper) {
                        drainFd(fd);
                        w.renderNow();
                    } else if (fd == w.blink_fd) {
                        drainFd(fd);
                        const p = w.activePane();
                        p.lock();
                        p.state.cursor_on = !p.state.cursor_on;
                        p.unlock();
                        w.scheduleRender();
                    } else {
                        for (w.panes.items) |p| {
                            if (fd == p.wake_fd) {
                                drainFd(fd);
                                p.dirty.store(false, .release);
                                w.scheduleRender();
                                break;
                            }
                        }
                    }
                }
            }
        }
    }
};

// Wayland listeners (all callbacks explicitly defined, never null)

fn onFrameDone(data: ?*anyopaque, cb: ?*c.wl_callback, _: u32) callconv(.c) void {
    const w: *WaylandApp.Window = @ptrCast(@alignCast(data.?));
    if (cb) |ptr| c.wl_callback_destroy(ptr);
    w.frame_cb = null;
    if (w.dirty.load(.acquire)) w.renderNow();
}

const frame_listener = c.wl_callback_listener{ .done = onFrameDone };

fn onFracScale(data: ?*anyopaque, _: ?*c.wp_fractional_scale_v1, scale: u32) callconv(.c) void {
    const w: *WaylandApp.Window = @ptrCast(@alignCast(data.?));
    if (scale == 0 or scale == w.scale_120) return;
    w.scale_120 = scale;
    const pt = w.activePane().state.font_size;
    w.reloadFontForScale(pt);
    w.applyResize(w.logical_w, w.logical_h);
}

const frac_scale_listener = c.wp_fractional_scale_v1_listener{ .preferred_scale = onFracScale };

fn onBgEffectCaps(data: ?*anyopaque, _: ?*c.ext_background_effect_manager_v1, flags: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.blur_supported = (flags & c.EXT_BACKGROUND_EFFECT_MANAGER_V1_CAPABILITY_BLUR) != 0;
    for (app.windows.items) |w| w.updateSurfaceOpacity();
}

const bg_effect_mgr_listener = c.ext_background_effect_manager_v1_listener{ .capabilities = onBgEffectCaps };

fn onXdgSurfaceConfigure(data: ?*anyopaque, xs: ?*c.xdg_surface, serial: u32) callconv(.c) void {
    const w: *WaylandApp.Window = @ptrCast(@alignCast(data.?));
    c.xdg_surface_ack_configure(xs, serial);
    w.configured = true;
    if (w.pending_w > 0 and w.pending_h > 0) {
        w.applyResize(w.pending_w, w.pending_h);
        w.pending_w = 0;
        w.pending_h = 0;
    }
    w.renderNow();
}

const xdg_surface_listener = c.xdg_surface_listener{ .configure = onXdgSurfaceConfigure };

fn onXdgToplevelConfigure(data: ?*anyopaque, _: ?*c.xdg_toplevel, width: i32, height: i32, _: ?*c.wl_array) callconv(.c) void {
    const w: *WaylandApp.Window = @ptrCast(@alignCast(data.?));
    if (width > 0 and height > 0) {
        w.pending_w = @intCast(width);
        w.pending_h = @intCast(height);
    }
}

fn onXdgToplevelClose(data: ?*anyopaque, _: ?*c.xdg_toplevel) callconv(.c) void {
    const w: *WaylandApp.Window = @ptrCast(@alignCast(data.?));
    w.should_close = true;
}

fn onXdgToplevelConfigureBounds(_: ?*anyopaque, _: ?*c.xdg_toplevel, _: i32, _: i32) callconv(.c) void {}
fn onXdgToplevelWmCaps(_: ?*anyopaque, _: ?*c.xdg_toplevel, _: ?*c.wl_array) callconv(.c) void {}

const xdg_toplevel_listener = c.xdg_toplevel_listener{
    .configure = onXdgToplevelConfigure,
    .close = onXdgToplevelClose,
    .configure_bounds = onXdgToplevelConfigureBounds,
    .wm_capabilities = onXdgToplevelWmCaps,
};

fn onWmPing(_: ?*anyopaque, wm: ?*c.xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(wm, serial);
}

const wm_base_listener = c.xdg_wm_base_listener{ .ping = onWmPing };

fn keysymToKey(sym: c.xkb_keysym_t) ?input.Key {
    return switch (sym) {
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        c.XKB_KEY_Page_Up => .page_up,
        c.XKB_KEY_Page_Down => .page_down,
        c.XKB_KEY_Insert => .insert,
        c.XKB_KEY_Delete => .delete,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => .tab,
        c.XKB_KEY_Escape => .escape,
        c.XKB_KEY_BackSpace => .backspace,
        c.XKB_KEY_KP_Add => .keypad_add,
        c.XKB_KEY_KP_Subtract => .keypad_subtract,
        c.XKB_KEY_F1...c.XKB_KEY_F24 => .function(@intCast(sym - c.XKB_KEY_F1 + 1)),
        else => {
            const cp = c.xkb_keysym_to_utf32(sym);
            if (cp >= 0x20 and cp < 0x110000 and cp != 0x7f) return .char(@intCast(cp));
            return null;
        },
    };
}

fn onKbKeymap(data: ?*anyopaque, _: ?*c.wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
    defer _ = linux.close(fd);
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
    const map_rc = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(map_rc) != .SUCCESS) return;
    const ptr: [*]const u8 = @ptrFromInt(map_rc);
    defer _ = linux.munmap(@alignCast(@constCast(ptr)), size);
    const km = c.xkb_keymap_new_from_string(app.xkb_ctx, @ptrCast(ptr), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
    const st = c.xkb_state_new(km) orelse {
        c.xkb_keymap_unref(km);
        return;
    };
    if (app.xkb_state) |old| c.xkb_state_unref(old);
    if (app.xkb_keymap) |old| c.xkb_keymap_unref(old);
    app.xkb_keymap = km;
    app.xkb_state = st;
}

fn onKbEnter(data: ?*anyopaque, _: ?*c.wl_keyboard, serial: u32, surface: ?*c.wl_surface, _: ?*c.wl_array) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    for (app.windows.items) |w| {
        if (w.surface == surface) {
            app.focused_win = w;
            const p = w.activePane();
            p.lock();
            p.state.focused = true;
            const wanted = p.state.term.modes.focus;
            p.unlock();
            if (wanted) p.pty.write("\x1b[I");
            if (app.text_input) |ti| {
                c.zwp_text_input_v3_enable(ti);
                c.zwp_text_input_v3_commit(ti);
            }
            w.scheduleRender();
            break;
        }
    }
}

fn onKbLeave(data: ?*anyopaque, _: ?*c.wl_keyboard, serial: u32, _: ?*c.wl_surface) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    disarmTimer(app.repeat_fd);
    app.repeat_key = null;
    if (app.text_input) |ti| {
        c.zwp_text_input_v3_disable(ti);
        c.zwp_text_input_v3_commit(ti);
    }
    app.ime_preedit.clearRetainingCapacity();
    if (app.focused_win) |w| {
        const p = w.activePane();
        p.lock();
        p.state.focused = false;
        const wanted = p.state.term.modes.focus;
        p.unlock();
        if (wanted) p.pty.write("\x1b[O");
        w.scheduleRender();
    }
}

fn onKbKey(data: ?*anyopaque, _: ?*c.wl_keyboard, serial: u32, _: u32, keycode: u32, state: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    const w = app.focused_win orelse return;
    const xs = app.xkb_state orelse return;
    const xkb_key = keycode + 8;
    const sym = c.xkb_state_key_get_one_sym(xs, xkb_key);
    const cp_raw = c.xkb_state_key_get_utf32(xs, xkb_key);
    const text_cp: ?u21 = if (cp_raw >= 0x20 and cp_raw < 0x110000 and cp_raw != 0x7f) @intCast(cp_raw) else null;
    const k = keysymToKey(sym) orelse return;

    if (state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
        app.dispatchKey(w, k, text_cp, .press);
        if (app.repeat_rate > 0) {
            app.repeat_key = k;
            app.repeat_cp = text_cp;
            const iv: u64 = @intCast(@divTrunc(std.time.ns_per_s, @as(i64, @max(1, app.repeat_rate))));
            setTimerNs(app.repeat_fd, @as(u64, @intCast(@max(1, app.repeat_delay))) * 1_000_000, iv);
        }
    } else {
        if (app.repeat_key == k) {
            disarmTimer(app.repeat_fd);
            app.repeat_key = null;
        }
        app.dispatchKey(w, k, text_cp, .release);
    }
}

fn onKbModifiers(data: ?*anyopaque, _: ?*c.wl_keyboard, serial: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    const xs = app.xkb_state orelse return;
    _ = c.xkb_state_update_mask(xs, depressed, latched, locked, 0, 0, group);
    app.kb_mods = .{
        .shift = c.xkb_state_mod_name_is_active(xs, "Shift", c.XKB_STATE_MODS_EFFECTIVE) > 0,
        .ctrl = c.xkb_state_mod_name_is_active(xs, "Control", c.XKB_STATE_MODS_EFFECTIVE) > 0,
        .alt = c.xkb_state_mod_name_is_active(xs, "Mod1", c.XKB_STATE_MODS_EFFECTIVE) > 0,
        .super = c.xkb_state_mod_name_is_active(xs, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0,
    };
}

fn onKbRepeatInfo(data: ?*anyopaque, _: ?*c.wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.repeat_rate = rate;
    app.repeat_delay = delay;
}

const keyboard_listener = c.wl_keyboard_listener{
    .keymap = onKbKeymap,
    .enter = onKbEnter,
    .leave = onKbLeave,
    .key = onKbKey,
    .modifiers = onKbModifiers,
    .repeat_info = onKbRepeatInfo,
};

fn onTiEnter(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: ?*c.wl_surface) callconv(.c) void {}
fn onTiLeave(data: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: ?*c.wl_surface) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.ime_preedit.clearRetainingCapacity();
    app.ime_pending_preedit.clearRetainingCapacity();
    app.ime_pending_commit.clearRetainingCapacity();
}
fn onTiPreedit(data: ?*anyopaque, _: ?*c.zwp_text_input_v3, text: [*c]const u8, _: i32, _: i32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.ime_pending_preedit.clearRetainingCapacity();
    if (text != null) app.ime_pending_preedit.appendSlice(app.gpa, std.mem.span(text)) catch {};
}
fn onTiCommit(data: ?*anyopaque, _: ?*c.zwp_text_input_v3, text: [*c]const u8) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.ime_pending_commit.clearRetainingCapacity();
    if (text != null) app.ime_pending_commit.appendSlice(app.gpa, std.mem.span(text)) catch {};
}
fn onTiDelete(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: u32, _: u32) callconv(.c) void {}
fn onTiDone(data: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.ime_preedit.clearRetainingCapacity();
    app.ime_preedit.appendSlice(app.gpa, app.ime_pending_preedit.items) catch {};
    const w = app.focused_win orelse return;
    if (app.ime_pending_commit.items.len > 0) {
        const p = w.activePane();
        p.pty.write(app.ime_pending_commit.items);
        app.ime_pending_commit.clearRetainingCapacity();
    }
    w.scheduleRender();
}

const text_input_listener = c.zwp_text_input_v3_listener{
    .enter = onTiEnter,
    .leave = onTiLeave,
    .preedit_string = onTiPreedit,
    .commit_string = onTiCommit,
    .delete_surrounding_text = onTiDelete,
    .done = onTiDone,
};

fn onPtrEnter(data: ?*anyopaque, _: ?*c.wl_pointer, serial: u32, surface: ?*c.wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.pointer_serial = serial;
    app.pointer_px_logical = .{ c.wl_fixed_to_int(sx), c.wl_fixed_to_int(sy) };
    app.pointer_win = null;
    for (app.windows.items) |w| if (w.surface == surface) {
        app.pointer_win = w;
        break;
    };
    app.setPointerShape(false, true);
}

fn onPtrLeave(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: ?*c.wl_surface) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.pointer_win) |w| {
        const p = w.activePane();
        p.lock();
        const had = p.state.hovered_url != null;
        p.state.clearHover();
        p.unlock();
        if (had) w.scheduleRender();
    }
    app.pointer_win = null;
    app.pointer_is_hand = false;
}

fn onPtrMotion(data: ?*anyopaque, _: ?*c.wl_pointer, time: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    const w = app.pointer_win orelse return;
    app.pointer_px_logical = .{ c.wl_fixed_to_int(sx), c.wl_fixed_to_int(sy) };
    const px = w.physX(app.pointer_px_logical[0]);
    const py = w.physY(app.pointer_px_logical[1]);
    const p = w.activePane();
    const at = p.cellAt(&w.font, px, py);
    var fx: appmod.Effects = .{};
    p.lock();
    p.state.mouseEvent(.motion, 3, at[0], at[1], px, py, @intCast(p.rect.h), time, 400, app.kb_mods, &fx);
    const over_url = p.state.hovered_url != null;
    p.unlock();
    app.setPointerShape(over_url, false);
    w.applyEffects(p, &fx);
}

fn onPtrButton(data: ?*anyopaque, _: ?*c.wl_pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    const w = app.pointer_win orelse return;
    const px = w.physX(app.pointer_px_logical[0]);
    const py = w.physY(app.pointer_px_logical[1]);

    if (state == c.WL_POINTER_BUTTON_STATE_PRESSED and button == 0x110) {
        const vp: mux.Rect = .{ .x = 0, .y = 0, .w = @intCast(w.renderer.gpu.getWidth()), .h = @intCast(w.renderer.gpu.getHeight()) };
        switch (w.workspace.hitTest(px, py, vp, w.tabBarH(), 2)) {
            .tab => |ti| {
                w.workspace.selectTab(ti);
                w.relayout();
                return;
            },
            .pane => |pid| {
                if (pid != w.workspace.activePane()) {
                    _ = w.workspace.focusPane(pid);
                    w.scheduleRender();
                }
            },
            .none => {},
        }
    }

    const b: u8 = switch (button) {
        0x110 => 0, // BTN_LEFT
        0x112 => 1, // BTN_MIDDLE
        0x111 => 2, // BTN_RIGHT
        else => return,
    };
    const p = w.activePane();
    const kind: appmod.MouseEventKind = if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) .press else .release;
    const at = p.cellAt(&w.font, px, py);
    var fx: appmod.Effects = .{};
    p.lock();
    p.state.mouseEvent(kind, b, at[0], at[1], px, py, @intCast(p.rect.h), time, 400, app.kb_mods, &fx);
    p.unlock();
    w.applyEffects(p, &fx);
}

fn onPtrAxis(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
    if (axis != c.WL_POINTER_AXIS_VERTICAL_SCROLL) return;
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    const w = app.pointer_win orelse return;
    app.axis_accum += c.wl_fixed_to_double(value);
    const step = 15.0;
    const ticks: i32 = @intFromFloat(@divTrunc(app.axis_accum, step));
    if (ticks == 0) return;
    app.axis_accum -= @as(f64, @floatFromInt(ticks)) * step;
    const px = w.physX(app.pointer_px_logical[0]);
    const py = w.physY(app.pointer_px_logical[1]);
    const p = w.activePane();
    const at = p.cellAt(&w.font, px, py);
    var fx: appmod.Effects = .{};
    p.lock();
    const lines = -ticks * p.state.cfg.scroll_multiplier;
    p.state.wheelEvent(lines, at[0], at[1], app.kb_mods, &fx);
    p.unlock();
    w.applyEffects(p, &fx);
}

fn onPtrFrame(_: ?*anyopaque, _: ?*c.wl_pointer) callconv(.c) void {}
fn onPtrAxisSource(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32) callconv(.c) void {}
fn onPtrAxisStop(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32) callconv(.c) void {}
fn onPtrAxisDiscrete(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: i32) callconv(.c) void {}
fn onPtrAxisValue120(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: i32) callconv(.c) void {}
fn onPtrAxisRelDir(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32) callconv(.c) void {}

const pointer_listener = c.wl_pointer_listener{
    .enter = onPtrEnter,
    .leave = onPtrLeave,
    .motion = onPtrMotion,
    .button = onPtrButton,
    .axis = onPtrAxis,
    .frame = onPtrFrame,
    .axis_source = onPtrAxisSource,
    .axis_stop = onPtrAxisStop,
    .axis_discrete = onPtrAxisDiscrete,
    .axis_value120 = onPtrAxisValue120,
    .axis_relative_direction = onPtrAxisRelDir,
};

fn onSeatCaps(data: ?*anyopaque, seat: ?*c.wl_seat, caps: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if ((caps & c.WL_SEAT_CAPABILITY_KEYBOARD) != 0 and app.keyboard == null) {
        app.keyboard = c.wl_seat_get_keyboard(seat);
        if (app.keyboard) |kb| _ = c.wl_keyboard_add_listener(kb, &keyboard_listener, app);
    }
    if ((caps & c.WL_SEAT_CAPABILITY_POINTER) != 0 and app.pointer == null) {
        app.pointer = c.wl_seat_get_pointer(seat);
        if (app.pointer) |p| _ = c.wl_pointer_add_listener(p, &pointer_listener, app);
    }
}

fn onSeatName(_: ?*anyopaque, _: ?*c.wl_seat, _: [*c]const u8) callconv(.c) void {}

const seat_listener = c.wl_seat_listener{ .capabilities = onSeatCaps, .name = onSeatName };

fn onDataSourceSend(data: ?*anyopaque, _: ?*c.wl_data_source, _: [*c]const u8, fd: i32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    server.writeAll(fd, app.clipboard_text.items) catch {};
    _ = linux.close(fd);
}

fn onDataSourceCancelled(data: ?*anyopaque, src: ?*c.wl_data_source) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.data_src == src) app.data_src = null;
    if (src) |s| c.wl_data_source_destroy(s);
}

fn onDataSourceTarget(_: ?*anyopaque, _: ?*c.wl_data_source, _: [*c]const u8) callconv(.c) void {}
fn onDataSourceNoop(_: ?*anyopaque, _: ?*c.wl_data_source) callconv(.c) void {}
fn onDataSourceAction(_: ?*anyopaque, _: ?*c.wl_data_source, _: u32) callconv(.c) void {}

const data_source_listener = c.wl_data_source_listener{
    .target = onDataSourceTarget,
    .send = onDataSourceSend,
    .cancelled = onDataSourceCancelled,
    .dnd_drop_performed = onDataSourceNoop,
    .dnd_finished = onDataSourceNoop,
    .action = onDataSourceAction,
};

fn onDataSelection(data: ?*anyopaque, _: ?*c.wl_data_device, offer: ?*c.wl_data_offer) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.current_offer) |old| c.wl_data_offer_destroy(old);
    app.current_offer = offer;
}

fn onDataOffer(_: ?*anyopaque, _: ?*c.wl_data_device, _: ?*c.wl_data_offer) callconv(.c) void {}
fn onDataEnter(_: ?*anyopaque, _: ?*c.wl_data_device, _: u32, _: ?*c.wl_surface, _: c.wl_fixed_t, _: c.wl_fixed_t, _: ?*c.wl_data_offer) callconv(.c) void {}
fn onDataLeave(_: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {}
fn onDataMotion(_: ?*anyopaque, _: ?*c.wl_data_device, _: u32, _: c.wl_fixed_t, _: c.wl_fixed_t) callconv(.c) void {}
fn onDataDrop(_: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {}

const data_device_listener = c.wl_data_device_listener{
    .data_offer = onDataOffer,
    .enter = onDataEnter,
    .leave = onDataLeave,
    .motion = onDataMotion,
    .drop = onDataDrop,
    .selection = onDataSelection,
};

fn onPrimSourceSend(data: ?*anyopaque, _: ?*c.zwp_primary_selection_source_v1, _: [*c]const u8, fd: i32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    server.writeAll(fd, app.primary_text.items) catch {};
    _ = linux.close(fd);
}

fn onPrimSourceCancelled(data: ?*anyopaque, src: ?*c.zwp_primary_selection_source_v1) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.prim_src == src) app.prim_src = null;
    if (src) |s| c.zwp_primary_selection_source_v1_destroy(s);
}

const prim_source_listener = c.zwp_primary_selection_source_v1_listener{
    .send = onPrimSourceSend,
    .cancelled = onPrimSourceCancelled,
};

fn onPrimOffer(_: ?*anyopaque, _: ?*c.zwp_primary_selection_device_v1, _: ?*c.zwp_primary_selection_offer_v1) callconv(.c) void {}
fn onPrimSelection(data: ?*anyopaque, _: ?*c.zwp_primary_selection_device_v1, offer: ?*c.zwp_primary_selection_offer_v1) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.prim_offer) |old| c.zwp_primary_selection_offer_v1_destroy(old);
    app.prim_offer = offer;
}

const prim_device_listener = c.zwp_primary_selection_device_v1_listener{
    .data_offer = onPrimOffer,
    .selection = onPrimSelection,
};

fn onRegistryGlobal(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    const iface = std.mem.span(iface_c);
    if (std.mem.eql(u8, iface, "wl_compositor")) {
        app.compositor = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_compositor_interface, @min(version, 4)));
    } else if (std.mem.eql(u8, iface, "wl_shm")) {
        app.shm = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_shm_interface, 1));
    } else if (std.mem.eql(u8, iface, "xdg_wm_base")) {
        app.wm_base = @ptrCast(c.wl_registry_bind(reg, name, &c.xdg_wm_base_interface, @min(version, 2)));
        if (app.wm_base) |wm| _ = c.xdg_wm_base_add_listener(wm, &wm_base_listener, app);
    } else if (std.mem.eql(u8, iface, "wl_seat")) {
        app.seat = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_seat_interface, @min(version, 5)));
        if (app.seat) |s| _ = c.wl_seat_add_listener(s, &seat_listener, app);
    } else if (std.mem.eql(u8, iface, "zxdg_decoration_manager_v1")) {
        app.decoration_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.zxdg_decoration_manager_v1_interface, 1));
    } else if (std.mem.eql(u8, iface, "wl_data_device_manager")) {
        app.data_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_data_device_manager_interface, @min(version, 3)));
    } else if (std.mem.eql(u8, iface, "zwp_primary_selection_device_manager_v1")) {
        app.prim_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.zwp_primary_selection_device_manager_v1_interface, 1));
    } else if (std.mem.eql(u8, iface, "wp_fractional_scale_manager_v1")) {
        app.frac_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.wp_fractional_scale_manager_v1_interface, 1));
    } else if (std.mem.eql(u8, iface, "wp_viewporter")) {
        app.viewporter = @ptrCast(c.wl_registry_bind(reg, name, &c.wp_viewporter_interface, 1));
    } else if (std.mem.eql(u8, iface, "zwp_text_input_manager_v3")) {
        app.text_input_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.zwp_text_input_manager_v3_interface, 1));
    } else if (std.mem.eql(u8, iface, "ext_background_effect_manager_v1")) {
        app.bg_effect_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.ext_background_effect_manager_v1_interface, 1));
        if (app.bg_effect_mgr) |bm| _ = c.ext_background_effect_manager_v1_add_listener(bm, &bg_effect_mgr_listener, app);
    }
}

fn onRegistryGlobalRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}

const registry_listener = c.wl_registry_listener{ .global = onRegistryGlobal, .global_remove = onRegistryGlobalRemove };
