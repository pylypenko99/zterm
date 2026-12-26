//! Linux Wayland front end supporting standalone and multi-window `--server` modes.
const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const appmod = @import("app");
const config = @import("config");
const input = @import("input");
const render = @import("render");
const Pty = @import("pty.zig").Pty;
const Font = @import("font.zig").Font;
const ShmGpu = @import("shm.zig").ShmGpu;
const server = @import("server.zig");

const Renderer = render.RendererFor(ShmGpu, Font);

pub const Options = struct {
    server_mode: bool = false,
    socket_path: ?[]const u8 = null,
    cols: ?usize = null,
    lines: ?usize = null,
    history: ?usize = null,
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

pub const WaylandApp = struct {
    gpa: std.mem.Allocator,
    base_cfg: config.Config,
    env: *const std.process.Environ.Map,
    opts: Options,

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

    // Pointer / keyboard
    keyboard: ?*c.wl_keyboard = null,
    pointer: ?*c.wl_pointer = null,
    cursor_theme: ?*c.wl_cursor_theme = null,
    cursor_surface: ?*c.wl_surface = null,
    cursor_text: ?*c.wl_cursor = null,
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
    pointer_px: [2]i32 = .{ 0, 0 },
    pointer_serial: u32 = 0,
    seat_serial: u32 = 0,
    axis_accum: f64 = 0,

    // Event loop
    epfd: linux.fd_t,
    server_fd: linux.fd_t = -1,
    socket_path: ?[]const u8 = null,
    windows: std.ArrayList(*Window) = .empty,
    running: bool = true,

    pub const Window = struct {
        app: *WaylandApp,
        gpa: std.mem.Allocator,
        state: appmod.State,
        pty: Pty,
        font: Font,
        renderer: Renderer,
        surface: *c.wl_surface,
        xdg_surface: *c.xdg_surface,
        toplevel: *c.xdg_toplevel,
        decoration: ?*c.zxdg_toplevel_decoration_v1 = null,
        frame_cb: ?*c.wl_callback = null,
        client_fd: linux.fd_t = -1,

        mutex: std.Io.Mutex = .init,
        reader_thread: ?std.Thread = null,
        pty_closed: std.atomic.Value(bool) = .init(false),
        dirty: std.atomic.Value(bool) = .init(true),
        ui_waiting: std.atomic.Value(bool) = .init(false),
        wake_fd: linux.fd_t,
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

        fn lock(w: *Window) void {
            w.ui_waiting.store(true, .release);
            w.mutex.lockUncancelable(std.Options.debug_io);
            w.ui_waiting.store(false, .release);
        }

        fn unlock(w: *Window) void {
            w.mutex.unlock(std.Options.debug_io);
        }

        fn readerMain(w: *Window) void {
            const buf = w.gpa.alloc(u8, 1 << 20) catch return;
            defer w.gpa.free(buf);
            while (w.pty.read(buf)) |data| {
                var i: usize = 0;
                while (i < data.len) {
                    while (w.ui_waiting.load(.acquire)) std.atomic.spinLoopHint();
                    w.mutex.lockUncancelable(std.Options.debug_io);
                    const end = @min(i + (64 << 10), data.len);
                    w.state.feed(data[i..end]);
                    if (w.state.term.reply.items.len > 0) {
                        w.pty.write(w.state.term.reply.items);
                        w.state.term.reply.clearRetainingCapacity();
                    }
                    w.mutex.unlock(std.Options.debug_io);
                    i = end;
                }
                if (!w.dirty.swap(true, .acq_rel)) {
                    const one: u64 = 1;
                    _ = linux.write(w.wake_fd, std.mem.asBytes(&one).ptr, 8);
                }
            }
            w.pty_closed.store(true, .release);
            const one: u64 = 1;
            _ = linux.write(w.wake_fd, std.mem.asBytes(&one).ptr, 8);
        }

        fn scheduleRender(w: *Window) void {
            w.dirty.store(true, .release);
            // Delayed-render coalescing: 0.5 ms lower, 8 ms upper.
            setTimerNs(w.timer_lower, 500_000, 0);
            if (!w.timer_upper_armed) {
                w.timer_upper_armed = true;
                setTimerNs(w.timer_upper, 8_000_000, 0);
            }
        }

        fn renderNow(w: *Window) void {
            if (!w.configured or w.frame_cb != null) return;
            disarmTimer(w.timer_lower);
            disarmTimer(w.timer_upper);
            w.timer_upper_armed = false;
            w.dirty.store(false, .release);

            w.lock();
            if (w.state.syncWait(nowMs())) {
                w.unlock();
                setTimerNs(w.timer_lower, 2_000_000, 0);
                return;
            }
            // Handle terminal events (title, OSC 52 clipboard)
            const ev = w.state.term.events;
            w.state.term.events = .{};
            if (ev.title and w.state.cfg.dynamic_title) {
                if (w.gpa.dupeSentinel(u8, w.state.term.title.items, 0) catch null) |tz| {
                    defer w.gpa.free(tz);
                    c.xdg_toplevel_set_title(w.toplevel, tz.ptr);
                }
            }
            if (ev.clipboard_set) {
                w.app.setClipboard(w.state.term.clipboard.items);
            }

            const bg = w.state.term.colors.bg;
            const px = w.state.cfg.pad_x;
            const py = w.state.cfg.pad_y;
            const built = w.renderer.build(&w.state.term, &w.font, w.state.frame(px, py));
            w.unlock();
            built catch return;
            if (w.renderer.atlas_full) {
                w.renderer.clearAtlas();
                w.scheduleRender();
                return;
            }

            w.renderer.present(bg) catch return;
            if (w.first_commit_done and w.renderer.gpu.pending_damage.items.len == 0) return;

            const wl_buf = w.renderer.gpu.currentBuffer() orelse return;
            c.wl_surface_attach(w.surface, wl_buf, 0, 0);
            if (!w.first_commit_done) {
                c.wl_surface_damage_buffer(w.surface, 0, 0, @intCast(w.renderer.gpu.width), @intCast(w.renderer.gpu.height));
                w.first_commit_done = true;
            } else {
                for (w.renderer.gpu.pending_damage.items) |d| {
                    c.wl_surface_damage_buffer(w.surface, d.x, d.y, d.w, d.h);
                }
            }
            w.renderer.gpu.markCommitted();
            const cb = c.wl_surface_frame(w.surface);
            if (cb != null) {
                _ = c.wl_callback_add_listener(cb, &frame_listener, w);
                w.frame_cb = cb;
            }
            c.wl_surface_commit(w.surface);
        }

        fn applyResize(w: *Window, width: u32, height: u32) void {
            if (width == 0 or height == 0) return;
            w.renderer.gpu.resize(width, height) catch return;
            const pad_x: u32 = @intCast(@max(0, w.state.cfg.pad_x * 2));
            const pad_y: u32 = @intCast(@max(0, w.state.cfg.pad_y * 2));
            const cols = @max(2, (width -| pad_x) / w.font.cell_w);
            const lines = @max(1, (height -| pad_y) / w.font.cell_h);
            w.lock();
            const changed = w.state.resize(cols, lines) catch false;
            w.unlock();
            if (changed) w.pty.resize(cols, lines);
            w.scheduleRender();
        }

        fn cellAt(w: *const Window, x: i32, y: i32) [2]usize {
            const col = @divFloor(x - w.state.cfg.pad_x, @as(i32, @intCast(w.font.cell_w)));
            const line = @divFloor(y - w.state.cfg.pad_y, @as(i32, @intCast(w.font.cell_h)));
            return .{
                @intCast(std.math.clamp(col, 0, @as(i32, @intCast(w.state.term.main.cols - 1)))),
                @intCast(std.math.clamp(line, 0, @as(i32, @intCast(w.state.term.main.lines - 1)))),
            };
        }

        fn applyEffects(w: *Window, fx: *appmod.Effects) void {
            if (fx.write_len > 0) w.pty.write(fx.writeSlice());
            if (fx.copy) {
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(w.gpa);
                w.lock();
                const ok = w.state.copySelection(w.gpa, false, &out) catch false;
                w.unlock();
                if (ok) w.app.setClipboard(out.items);
            }
            if (fx.paste) w.app.requestPaste(w);
            if (fx.font_size) |sz| {
                const clamped = std.math.clamp(sz, 6.0, 96.0);
                if (Font.init(w.gpa, w.state.cfg.font_family, clamped * 96.0 / 72.0)) |nf| {
                    w.font.deinit();
                    w.font = nf;
                    w.state.font_size = clamped;
                    w.renderer.clearAtlas();
                    w.applyResize(w.renderer.gpu.width, w.renderer.gpu.height);
                } else |_| {}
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
                _ = w.app.createWindow(w.state.cfg.shell, w.state.cfg.cwd, null, -1) catch {};
            }
            if (fx.quit) w.should_close = true;
            if (fx.redraw) w.scheduleRender();
        }

        fn destroy(w: *Window) void {
            const epfd = w.app.epfd;
            epollDel(epfd, w.wake_fd);
            epollDel(epfd, w.timer_lower);
            epollDel(epfd, w.timer_upper);
            epollDel(epfd, w.blink_fd);
            const exit_code = w.pty.close();
            if (w.reader_thread) |th| th.join();
            if (w.client_fd >= 0) server.sendExit(w.client_fd, exit_code);
            if (w.frame_cb) |cb| c.wl_callback_destroy(cb);
            if (w.decoration) |d| c.zxdg_toplevel_decoration_v1_destroy(d);
            c.xdg_toplevel_destroy(w.toplevel);
            c.xdg_surface_destroy(w.xdg_surface);
            c.wl_surface_destroy(w.surface);
            _ = linux.close(w.wake_fd);
            _ = linux.close(w.timer_lower);
            _ = linux.close(w.timer_upper);
            _ = linux.close(w.blink_fd);
            w.renderer.gpu.deinit();
            w.renderer.deinit();
            w.font.deinit();
            w.state.deinit();
            w.gpa.destroy(w);
        }
    };

    pub fn init(gpa: std.mem.Allocator, cfg: config.Config, env: *const std.process.Environ.Map, opts: Options) !*WaylandApp {
        const display = c.wl_display_connect(null) orelse return error.WaylandConnect;
        errdefer c.wl_display_disconnect(display);
        const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
        const xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContext;

        const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (linux.errno(ep_rc) != .SUCCESS) return error.Epoll;
        const epfd: linux.fd_t = @intCast(ep_rc);

        const app = try gpa.create(WaylandApp);
        app.* = .{
            .gpa = gpa,
            .base_cfg = cfg,
            .env = env,
            .opts = opts,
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
        app.cursor_theme = c.wl_cursor_theme_load(null, 24, app.shm.?);
        if (app.cursor_theme) |ct| {
            app.cursor_text = c.wl_cursor_theme_get_cursor(ct, "xterm") orelse c.wl_cursor_theme_get_cursor(ct, "left_ptr");
        }
        app.cursor_surface = c.wl_compositor_create_surface(app.compositor.?);

        epollAdd(epfd, c.wl_display_get_fd(display));
        epollAdd(epfd, app.repeat_fd);

        if (opts.server_mode) {
            const sp = opts.socket_path orelse try server.defaultSocketPath(gpa, env);
            app.socket_path = sp;
            app.server_fd = try server.listen(sp);
            epollAdd(epfd, app.server_fd);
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
            if (app.opts.socket_path == null) app.gpa.free(sp);
        }
        if (app.repeat_fd >= 0) _ = linux.close(app.repeat_fd);
        _ = linux.close(app.epfd);
        app.clipboard_text.deinit(app.gpa);
        if (app.data_src) |ds| c.wl_data_source_destroy(ds);
        if (app.current_offer) |o| c.wl_data_offer_destroy(o);
        if (app.data_dev) |dd| c.wl_data_device_destroy(dd);
        if (app.data_mgr) |dm| c.wl_data_device_manager_destroy(dm);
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
        app.gpa.destroy(app);
    }

    pub fn createWindow(app: *WaylandApp, argv: []const []const u8, cwd: ?[]const u8, raw_env: ?[]const []const u8, client_fd: linux.fd_t) !*Window {
        var cfg = app.base_cfg;
        if (app.opts.cols) |v| cfg.cols = v;
        if (app.opts.lines) |v| cfg.lines = v;
        if (app.opts.history) |v| cfg.history = v;

        const font = try Font.init(app.gpa, cfg.font_family, cfg.font_size * 96.0 / 72.0);
        const width: u32 = @intCast(cfg.cols * font.cell_w + @as(usize, @intCast(@max(0, cfg.pad_x * 2))));
        const height: u32 = @intCast(cfg.lines * font.cell_h + @as(usize, @intCast(@max(0, cfg.pad_y * 2))));

        const surface = c.wl_compositor_create_surface(app.compositor.?) orelse return error.Surface;
        const xdg_surface = c.xdg_wm_base_get_xdg_surface(app.wm_base.?, surface) orelse return error.XdgSurface;
        const toplevel = c.xdg_surface_get_toplevel(xdg_surface) orelse return error.Toplevel;

        const w = try app.gpa.create(Window);
        const title_z = try app.gpa.dupeSentinel(u8, cfg.title, 0);
        defer app.gpa.free(title_z);

        const pty = if (raw_env) |re|
            try Pty.spawnRawEnv(app.gpa, re, argv, cwd, cfg.cols, cfg.lines)
        else blk: {
            var extra: std.ArrayList([2][]const u8) = .empty;
            defer extra.deinit(app.gpa);
            try extra.append(app.gpa, .{ "TERM", "xterm-256color" });
            try extra.append(app.gpa, .{ "COLORTERM", "truecolor" });
            try extra.append(app.gpa, .{ "TERM_PROGRAM", "zterm" });
            for (cfg.env) |e| try extra.append(app.gpa, e);
            break :blk try Pty.spawnWithEnv(app.gpa, app.env, extra.items, argv, cwd, cfg.cols, cfg.lines);
        };

        var state = try appmod.State.init(app.gpa, cfg);
        state.term.base_colors = cfg.colors;
        state.term.colors = cfg.colors;

        w.* = .{
            .app = app,
            .gpa = app.gpa,
            .state = state,
            .pty = pty,
            .font = font,
            .renderer = .{
                .gpa = app.gpa,
                .gpu = try ShmGpu.init(app.gpa, app.shm.?, width, height, app.opts.log_render_timer),
            },
            .surface = surface,
            .xdg_surface = xdg_surface,
            .toplevel = toplevel,
            .client_fd = client_fd,
            .wake_fd = try createEventFd(),
            .timer_lower = try createTimerFd(),
            .timer_upper = try createTimerFd(),
            .blink_fd = try createTimerFd(),
        };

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
        c.wl_surface_commit(surface);

        epollAdd(app.epfd, w.wake_fd);
        epollAdd(app.epfd, w.timer_lower);
        epollAdd(app.epfd, w.timer_upper);
        epollAdd(app.epfd, w.blink_fd);
        if (cfg.cursor.blink) {
            const iv = @as(u64, cfg.blink_interval) * 1_000_000;
            setTimerNs(w.blink_fd, iv, iv);
        }

        w.reader_thread = try std.Thread.spawn(.{}, Window.readerMain, .{w});
        try app.windows.append(app.gpa, w);
        if (app.focused_win == null) app.focused_win = w;
        return w;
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

    fn requestPaste(app: *WaylandApp, w: *Window) void {
        const offer = app.current_offer orelse return;
        var fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return;
        c.wl_data_offer_receive(offer, "text/plain;charset=utf-8", fds[1]);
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

        w.lock();
        const bracketed = w.state.term.modes.bracketed_paste;
        w.state.resetToBottom();
        w.unlock();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(w.gpa);
        appmod.State.formatPaste(w.gpa, text.items, bracketed, &out) catch return;
        w.pty.write(out.items);
        w.scheduleRender();
    }

    fn acceptClient(app: *WaylandApp) void {
        while (server.accept(app.server_fd)) |cfd| {
            var req = server.recvRequest(app.gpa, cfd) catch {
                _ = linux.close(cfd);
                continue;
            };
            defer req.deinit(app.gpa);
            const argv: []const []const u8 = if (req.argv.len > 0) req.argv else app.base_cfg.shell;
            _ = app.createWindow(argv, req.cwd, if (req.env.len > 0) req.env else null, cfd) catch {
                server.sendExit(cfd, 1);
            };
        }
    }

    fn dispatchKey(app: *WaylandApp, w: *Window, key: input.Key, text_cp: ?u21, kind: input.KeyEventKind) void {
        var fx: appmod.Effects = .{};
        w.lock();
        const search_or_vi = w.state.search.active or w.state.vi_mode;
        w.state.keyEvent(key, text_cp, app.kb_mods, kind, &fx);
        if (fx.unhandled and !search_or_vi and kind != .release) {
            w.state.resetToBottom();
        }
        w.unlock();
        w.applyEffects(&fx);
        if (fx.unhandled and !search_or_vi and kind != .release) {
            if (text_cp) |cp| {
                var buf: [5]u8 = undefined;
                buf[0] = 0x1b;
                if (app.kb_mods.ctrl and cp < 128) {
                    const ch = std.ascii.toLower(@intCast(cp));
                    if (ch >= 'a' and ch <= 'z') {
                        const ctrl_b: u8 = ch - 'a' + 1;
                        if (app.kb_mods.alt) {
                            w.pty.write(&.{ 0x1b, ctrl_b });
                        } else {
                            w.pty.write(&.{ctrl_b});
                        }
                        w.scheduleRender();
                        return;
                    }
                }
                const n = std.unicode.utf8Encode(cp, buf[1..]) catch return;
                w.pty.write(if (app.kb_mods.alt) buf[0 .. n + 1] else buf[1 .. n + 1]);
                w.scheduleRender();
            }
        }
    }

    pub fn run(app: *WaylandApp) void {
        const wl_fd = c.wl_display_get_fd(app.display);
        var events: [64]linux.epoll_event = undefined;
        while (app.running) {
            // Reap closed windows
            var wi: usize = 0;
            while (wi < app.windows.items.len) {
                const w = app.windows.items[wi];
                if (w.should_close or w.pty_closed.load(.acquire)) {
                    if (app.focused_win == w) app.focused_win = null;
                    if (app.pointer_win == w) app.pointer_win = null;
                    _ = app.windows.swapRemove(wi);
                    w.destroy();
                    continue;
                }
                wi += 1;
            }
            if (!app.opts.server_mode and app.windows.items.len == 0) break;

            // Prepare Wayland read without deadlocking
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
                    if (fd == w.wake_fd) {
                        drainFd(fd);
                        if (w.pty_closed.load(.acquire)) {
                            w.should_close = true;
                        } else {
                            w.scheduleRender();
                        }
                    } else if (fd == w.timer_lower or fd == w.timer_upper) {
                        drainFd(fd);
                        w.renderNow();
                    } else if (fd == w.blink_fd) {
                        drainFd(fd);
                        w.lock();
                        w.state.cursor_on = !w.state.cursor_on;
                        w.unlock();
                        w.scheduleRender();
                    }
                }
            }
        }
    }
};

// Wayland listeners

fn onFrameDone(data: ?*anyopaque, cb: ?*c.wl_callback, _: u32) callconv(.c) void {
    const w: *WaylandApp.Window = @ptrCast(@alignCast(data.?));
    if (cb) |ptr| c.wl_callback_destroy(ptr);
    w.frame_cb = null;
    if (w.dirty.load(.acquire)) w.renderNow();
}

const frame_listener = c.wl_callback_listener{ .done = onFrameDone };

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
            w.lock();
            w.state.focused = true;
            const wanted = w.state.term.modes.focus;
            w.unlock();
            if (wanted) w.pty.write("\x1b[I");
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
    if (app.focused_win) |w| {
        w.lock();
        w.state.focused = false;
        const wanted = w.state.term.modes.focus;
        w.unlock();
        if (wanted) w.pty.write("\x1b[O");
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

fn onPtrEnter(data: ?*anyopaque, ptr: ?*c.wl_pointer, serial: u32, surface: ?*c.wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.pointer_serial = serial;
    app.pointer_px = .{ c.wl_fixed_to_int(sx), c.wl_fixed_to_int(sy) };
    app.pointer_win = null;
    for (app.windows.items) |w| if (w.surface == surface) {
        app.pointer_win = w;
        break;
    };
    if (app.cursor_text) |cur| if (app.cursor_surface) |cs| {
        const img = cur.*.images[0];
        c.wl_pointer_set_cursor(ptr, serial, cs, @intCast(img.*.hotspot_x), @intCast(img.*.hotspot_y));
        c.wl_surface_attach(cs, c.wl_cursor_image_get_buffer(img), 0, 0);
        c.wl_surface_damage_buffer(cs, 0, 0, @intCast(img.*.width), @intCast(img.*.height));
        c.wl_surface_commit(cs);
    };
}

fn onPtrLeave(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: ?*c.wl_surface) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.pointer_win = null;
}

fn onPtrMotion(data: ?*anyopaque, _: ?*c.wl_pointer, time: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    const w = app.pointer_win orelse return;
    app.pointer_px = .{ c.wl_fixed_to_int(sx), c.wl_fixed_to_int(sy) };
    const at = w.cellAt(app.pointer_px[0], app.pointer_px[1]);
    var fx: appmod.Effects = .{};
    w.lock();
    w.state.mouseEvent(.motion, 3, at[0], at[1], app.pointer_px[0], app.pointer_px[1], @intCast(w.renderer.gpu.height), time, 400, app.kb_mods, &fx);
    w.unlock();
    w.applyEffects(&fx);
}

fn onPtrButton(data: ?*anyopaque, _: ?*c.wl_pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    const w = app.pointer_win orelse return;
    const b: u8 = switch (button) {
        0x110 => 0, // BTN_LEFT
        0x112 => 1, // BTN_MIDDLE
        0x111 => 2, // BTN_RIGHT
        else => return,
    };
    const kind: appmod.MouseEventKind = if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) .press else .release;
    const at = w.cellAt(app.pointer_px[0], app.pointer_px[1]);
    var fx: appmod.Effects = .{};
    w.lock();
    w.state.mouseEvent(kind, b, at[0], at[1], app.pointer_px[0], app.pointer_px[1], @intCast(w.renderer.gpu.height), time, 400, app.kb_mods, &fx);
    w.unlock();
    w.applyEffects(&fx);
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
    const at = w.cellAt(app.pointer_px[0], app.pointer_px[1]);
    var fx: appmod.Effects = .{};
    w.lock();
    // Positive axis value = scroll down (negative history offset delta).
    const lines = -ticks * w.state.cfg.scroll_multiplier;
    w.state.wheelEvent(lines, at[0], at[1], app.kb_mods, &fx);
    w.unlock();
    w.applyEffects(&fx);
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
    }
}

fn onRegistryGlobalRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}

const registry_listener = c.wl_registry_listener{ .global = onRegistryGlobal, .global_remove = onRegistryGlobalRemove };
