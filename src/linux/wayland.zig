//! Linux Wayland frontend coordinator: Wayland globals, IPC server, event loop, and registry.
//! Window/Pane logic lives in `wl_window.zig`, input/IME in `wl_input.zig`, clipboard in `wl_clipboard.zig`.
const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const core = @import("core");
const appmod = @import("app");
const config = @import("config");
const input = @import("input");
const fontmod = @import("font.zig");
const FontCache = fontmod.FontCache;
const Font = fontmod.Font;
const gpu_mod = @import("gpu.zig");
const LinuxGpu = gpu_mod.LinuxGpu;
const server = @import("server.zig");
const ConfigWatch = @import("config_watch.zig").ConfigWatch;
const wl_util = @import("wl_util.zig");
const wl_window = @import("wl_window.zig");
const wl_input = @import("wl_input.zig");
const wl_clipboard = @import("wl_clipboard.zig");
const portal_theme = @import("portal_theme.zig");
const PortalTheme = portal_theme.PortalTheme;
const Pty = @import("pty.zig").Pty;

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
    log_latency: bool = false,
    startup_log: ?[]const u8 = null,
    restore_session: bool = false,
    session_path: ?[]const u8 = null,
    open_config_editor: bool = false,
    pre_server_fd: linux.fd_t = -1,
    pre_socket_path: ?[]u8 = null,
};

pub const PointerShape = enum { text, hand, resize_ew, resize_ns, grab };

pub const OfferCaps = struct {
    offer: *c.wl_data_offer,
    has_uri_list: bool = false,
    has_utf8: bool = false,
    has_plain: bool = false,
};

pub const WaylandApp = struct {
    pub const Pane = wl_window.Pane;
    pub const Window = wl_window.Window;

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
    offer_caps: [16]?OfferCaps = @splat(null),
    dnd_offer: ?*c.wl_data_offer = null,
    dnd_win: ?*Window = null,
    dnd_serial: u32 = 0,
    dnd_pos: [2]c.wl_fixed_t = .{ 0, 0 },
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

    // Cursor shape, activation, toplevel icon
    cursor_shape_mgr: ?*c.wp_cursor_shape_manager_v1 = null,
    cursor_shape_dev: ?*c.wp_cursor_shape_device_v1 = null,
    activation: ?*c.xdg_activation_v1 = null,
    icon_mgr: ?*c.xdg_toplevel_icon_manager_v1 = null,
    toplevel_icon: ?*c.xdg_toplevel_icon_v1 = null,

    // Portal system color-scheme monitor (`modules.theme.mode = "auto"`)
    portal_theme: PortalTheme = .{},
    system_is_dark: ?bool = null,

    // IME text-input-v3
    text_input_mgr: ?*c.zwp_text_input_manager_v3 = null,
    text_input: ?*c.zwp_text_input_v3 = null,
    ime_preedit: std.ArrayList(u8) = .empty,
    ime_pending_preedit: std.ArrayList(u8) = .empty,
    ime_pending_commit: std.ArrayList(u8) = .empty,

    // Pointer / keyboard
    keyboard: ?*c.wl_keyboard = null,
    pointer: ?*c.wl_pointer = null,
    cursor_theme_loaded: bool = false,
    cursor_theme: ?*c.wl_cursor_theme = null,
    cursor_surface: ?*c.wl_surface = null,
    cursor_text: ?*c.wl_cursor = null,
    cursor_hand: ?*c.wl_cursor = null,
    cursor_ew: ?*c.wl_cursor = null,
    cursor_ns: ?*c.wl_cursor = null,
    cursor_grab: ?*c.wl_cursor = null,
    pointer_shape: PointerShape = .text,
    pointer_hidden: bool = false,
    xkb_ctx: *c.xkb_context,
    xkb_keymap: ?*c.xkb_keymap = null,
    xkb_state: ?*c.xkb_state = null,
    kb_mods: input.Mods = .{},
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,
    repeat_fd: linux.fd_t = -1,
    repeat_key: ?input.Key = null,
    repeat_code: u32 = 0,
    repeat_cp: ?u21 = null,

    focused_win: ?*Window = null,
    pointer_win: ?*Window = null,
    pointer_pos_fixed: [2]c.wl_fixed_t = .{ 0, 0 },
    pointer_serial: u32 = 0,
    seat_serial: u32 = 0,
    axis_accum: f64 = 0,

    // Event loop + IPC + live config watch
    epfd: linux.fd_t,
    server_fd: linux.fd_t = -1,
    config_watch: ConfigWatch,
    reload_timer_fd: linux.fd_t = -1,
    socket_path: ?[]u8 = null,
    windows: std.ArrayList(*Window) = .empty,
    detached_sessions: std.ArrayList(wl_window.DetachedSession) = .empty,
    running: bool = true,

    pub fn init(gpa: std.mem.Allocator, cfg: config.Config, cfg_path: []const u8, initial_imports: []const []const u8, io: std.Io, env: *const std.process.Environ.Map, opts: Options) !*WaylandApp {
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
        const cw = ConfigWatch.init(gpa) catch ConfigWatch{ .gpa = gpa, .fd = -1 };
        const reload_timer = try wl_util.createTimerFd();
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
            .config_watch = cw,
            .reload_timer_fd = reload_timer,
            .repeat_fd = try wl_util.createTimerFd(),
        };
        _ = c.wl_registry_add_listener(registry, &registry_listener, app);
        _ = c.wl_display_roundtrip(display);
        if (app.compositor == null or app.shm == null or app.wm_base == null) return error.MissingGlobals;
        if (app.data_mgr) |dm| if (app.seat) |seat| {
            app.data_dev = c.wl_data_device_manager_get_data_device(dm, seat);
            if (app.data_dev) |dd| _ = c.wl_data_device_add_listener(dd, &wl_clipboard.data_device_listener, app);
        };
        if (cfg.modules.primary_selection.enabled) if (app.prim_mgr) |pm| if (app.seat) |seat| {
            app.prim_dev = c.zwp_primary_selection_device_manager_v1_get_device(pm, seat);
            if (app.prim_dev) |pd| _ = c.zwp_primary_selection_device_v1_add_listener(pd, &wl_clipboard.prim_device_listener, app);
        };
        if (cfg.modules.ime.enabled) if (app.text_input_mgr) |tm| if (app.seat) |seat| {
            app.text_input = c.zwp_text_input_manager_v3_get_text_input(tm, seat);
            if (app.text_input) |ti| _ = c.zwp_text_input_v3_add_listener(ti, &wl_input.text_input_listener, app);
        };
        wl_util.epollAdd(epfd, c.wl_display_get_fd(display));
        wl_util.epollAdd(epfd, app.repeat_fd);
        wl_util.epollAdd(epfd, app.reload_timer_fd);
        if (app.config_watch.fd >= 0) {
            wl_util.epollAdd(epfd, app.config_watch.fd);
            app.refreshConfigWatch(initial_imports);
        }
        if (cfg.modules.theme.enabled and cfg.modules.theme.mode == .auto) {
            if (app.portal_theme.start(gpa, env)) {
                wl_util.epollAdd(epfd, app.portal_theme.fd);
            }
        }

        // Listen on an IPC socket when enabled (always in --server mode; standalone gated by standalone_socket).
        if (opts.pre_server_fd >= 0) {
            app.server_fd = opts.pre_server_fd;
            app.socket_path = opts.pre_socket_path;
            wl_util.epollAdd(epfd, app.server_fd);
        } else {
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
                    wl_util.epollAdd(epfd, sfd);
                } else |_| {
                    gpa.free(sp);
                    if (opts.server_mode) return error.Listen;
                }
            }
        }
        // Pre-warm default font in --server so the first client window renders immediately.
        if (opts.server_mode) {
            if (Font.acquireSpec(&app.font_cache, wl_window.fontSpec(&cfg), cfg.font_size * 96.0 / 72.0, cfg.modules.ligatures.enabled, cfg.modules.color_emoji.enabled)) |warm_font| {
                var wf = warm_font;
                wf.deinit();
            } else |_| {}
        }
        return app;
    }

    pub fn deinit(app: *WaylandApp) void {
        for (app.windows.items) |w| w.destroy();
        app.windows.deinit(app.gpa);
        for (app.detached_sessions.items) |*ds| ds.destroy(app.gpa);
        app.detached_sessions.deinit(app.gpa);
        if (app.server_fd >= 0) _ = linux.close(app.server_fd);
        if (app.socket_path) |sp| {
            if (app.gpa.dupeSentinel(u8, sp, 0) catch null) |spz| {
                defer app.gpa.free(spz);
                _ = linux.unlink(spz.ptr);
            }
            app.gpa.free(sp);
        }
        if (app.repeat_fd >= 0) _ = linux.close(app.repeat_fd);
        if (app.reload_timer_fd >= 0) _ = linux.close(app.reload_timer_fd);
        app.portal_theme.stop();
        app.config_watch.deinit();
        _ = linux.close(app.epfd);
        app.clipboard_text.deinit(app.gpa);
        app.primary_text.deinit(app.gpa);
        app.ime_preedit.deinit(app.gpa);
        app.ime_pending_preedit.deinit(app.gpa);
        app.ime_pending_commit.deinit(app.gpa);
        if (app.data_src) |ds| c.wl_data_source_destroy(ds);
        if (app.dnd_offer) |doff| {
            if (doff != app.current_offer) c.wl_data_offer_destroy(doff);
            app.dnd_offer = null;
        }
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
        if (app.toplevel_icon) |ti| c.xdg_toplevel_icon_v1_destroy(ti);
        if (app.icon_mgr) |im| c.xdg_toplevel_icon_manager_v1_destroy(im);
        if (app.activation) |act| c.xdg_activation_v1_destroy(act);
        if (app.frac_mgr) |fm| c.wp_fractional_scale_manager_v1_destroy(fm);
        if (app.viewporter) |vp| c.wp_viewporter_destroy(vp);
        if (app.cursor_shape_dev) |csd| c.wp_cursor_shape_device_v1_destroy(csd);
        if (app.cursor_shape_mgr) |csm| c.wp_cursor_shape_manager_v1_destroy(csm);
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

    fn initWindowSurface(app: *WaylandApp, w: *Window, title: []const u8) !void {
        if (w.cfg.modules.fractional_scale.enabled) {
            if (app.frac_mgr) |fm| {
                w.frac_scale = c.wp_fractional_scale_manager_v1_get_fractional_scale(fm, w.surface);
                if (w.frac_scale) |fs| _ = c.wp_fractional_scale_v1_add_listener(fs, &wl_window.frac_scale_listener, w);
            }
            if (app.viewporter) |vp_mgr| {
                w.viewport = c.wp_viewporter_get_viewport(vp_mgr, w.surface);
            }
        }

        const title_z = try app.gpa.dupeSentinel(u8, title, 0);
        defer app.gpa.free(title_z);
        const app_id_src = if (w.cfg.window_class_instance.len > 0) w.cfg.window_class_instance else "zterm";
        const app_id_z = try app.gpa.dupeSentinel(u8, app_id_src, 0);
        defer app.gpa.free(app_id_z);

        _ = c.xdg_surface_add_listener(w.xdg_surface, &wl_window.xdg_surface_listener, w);
        _ = c.xdg_toplevel_add_listener(w.toplevel, &wl_window.xdg_toplevel_listener, w);
        c.xdg_toplevel_set_app_id(w.toplevel, app_id_z.ptr);
        c.xdg_toplevel_set_title(w.toplevel, title_z.ptr);
        if (app.decoration_mgr) |dm| {
            w.decoration = c.zxdg_decoration_manager_v1_get_toplevel_decoration(dm, w.toplevel);
            if (w.decoration) |d| {
                const mode: u32 = if (w.cfg.decorations == .none)
                    c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE
                else
                    c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE;
                c.zxdg_toplevel_decoration_v1_set_mode(d, mode);
            }
        }
        if (app.icon_mgr) |im| {
            if (app.toplevel_icon == null) {
                if (c.xdg_toplevel_icon_manager_v1_create_icon(im)) |icon| {
                    c.xdg_toplevel_icon_v1_set_name(icon, "zterm");
                    app.toplevel_icon = icon;
                }
            }
            if (app.toplevel_icon) |icon| {
                c.xdg_toplevel_icon_manager_v1_set_icon(im, w.toplevel, icon);
            }
        }
        if (w.cfg.start_maximized) c.xdg_toplevel_set_maximized(w.toplevel);
        if (w.cfg.start_fullscreen) c.xdg_toplevel_set_fullscreen(w.toplevel, null);
        w.updateSurfaceOpacity();
        c.wl_surface_commit(w.surface);

        wl_util.epollAdd(app.epfd, w.timer_lower);
        wl_util.epollAdd(app.epfd, w.timer_upper);
        wl_util.epollAdd(app.epfd, w.blink_fd);
        if (w.session_name != null and w.client_fd >= 0) {
            wl_util.epollAdd(app.epfd, w.client_fd);
        }
        w.last_activity_ms = wl_util.nowMs();
        w.blink_paused = false;
        if (w.cfg.cursor.blink) {
            const iv = @as(u64, w.cfg.blink_interval) * 1_000_000;
            wl_util.setTimerNs(w.blink_fd, iv, iv);
        }
    }

    pub fn createWindow(app: *WaylandApp, argv: []const []const u8, cwd: ?[]const u8, raw_env: ?[]const []const u8, client_fd: linux.fd_t, session_name: ?[]const u8) !*Window {
        return app.createWindowInternal(null, argv, cwd, raw_env, client_fd, session_name, null, 0);
    }

    pub fn createWindowWithPrePty(app: *WaylandApp, argv: []const []const u8, cwd: ?[]const u8, pre_pty: ?Pty, pre_spawn_ns: u64) !*Window {
        return app.createWindowInternal(null, argv, cwd, null, -1, null, pre_pty, pre_spawn_ns);
    }

    pub fn createWindowWithProfile(app: *WaylandApp, prof: *const config.Profile, argv_override: ?[]const []const u8, cwd_override: ?[]const u8, raw_env: ?[]const []const u8, client_fd: linux.fd_t, session_name: ?[]const u8) !*Window {
        const argv = argv_override orelse prof.shell orelse app.base_cfg.shell;
        const cwd = cwd_override orelse prof.cwd orelse app.base_cfg.cwd;
        return app.createWindowInternal(prof, argv, cwd, raw_env, client_fd, session_name, null, 0);
    }

    pub fn createWindowWithProfileAndPrePty(app: *WaylandApp, prof: *const config.Profile, argv_override: ?[]const []const u8, cwd_override: ?[]const u8, pre_pty: ?Pty, pre_spawn_ns: u64) !*Window {
        const argv = argv_override orelse prof.shell orelse app.base_cfg.shell;
        const cwd = cwd_override orelse prof.cwd orelse app.base_cfg.cwd;
        return app.createWindowInternal(prof, argv, cwd, null, -1, null, pre_pty, pre_spawn_ns);
    }

    fn createWindowInternal(app: *WaylandApp, prof: ?*const config.Profile, argv: []const []const u8, cwd: ?[]const u8, raw_env: ?[]const []const u8, client_fd: linux.fd_t, session_name: ?[]const u8, pre_pty: ?Pty, pre_spawn_ns: u64) !*Window {
        var pty_owned = pre_pty;
        errdefer {
            if (pty_owned) |*pp| _ = pp.close();
        }

        var cfg = app.base_cfg;
        if (app.opts.cols) |v| cfg.cols = v;
        if (app.opts.lines) |v| cfg.lines = v;
        if (app.opts.history) |v| cfg.history = v;
        if (prof) |pr| {
            if (pr.opacity) |op| cfg.opacity = std.math.clamp(op, 0.10, 1.0);
        }

        const init_pt = if (prof) |pr| (pr.font_size orelse cfg.font_size) else cfg.font_size;
        var spec = wl_window.fontSpec(&cfg);
        if (prof) |pr| if (pr.font_family) |ff| {
            spec.normal = ff;
            spec.bold = null;
            spec.italic = null;
            spec.bold_italic = null;
        };
        const font = try Font.acquireSpec(&app.font_cache, spec, init_pt * 96.0 / 72.0, cfg.modules.ligatures.enabled, cfg.modules.color_emoji.enabled);
        const width: u32 = @intCast(cfg.cols * font.cell_w + @as(usize, @intCast(@max(0, cfg.pad_x * 2))));
        const height: u32 = @intCast(cfg.lines * font.cell_h + @as(usize, @intCast(@max(0, cfg.pad_y * 2))));

        const surface = c.wl_compositor_create_surface(app.compositor.?) orelse return error.Surface;
        const xdg_surface = c.xdg_wm_base_get_xdg_surface(app.wm_base.?, surface) orelse return error.XdgSurface;
        const toplevel = c.xdg_surface_get_toplevel(xdg_surface) orelse return error.Toplevel;

        var gpu = try LinuxGpu.init(app.gpa, cfg.renderer, app.display, surface, app.shm.?, width, height, app.opts.log_render_timer);
        gpu.setGammaBlending(cfg.modules.renderer.gamma_blending);
        gpu.setTextContrast(cfg.font_contrast);

        const sname_dup: ?[]u8 = if (session_name) |sn| try app.gpa.dupe(u8, sn) else null;
        errdefer if (sname_dup) |s| app.gpa.free(s);

        const w = try app.gpa.create(Window);
        w.* = .{
            .app = app,
            .gpa = app.gpa,
            .cfg = cfg,
            .font = font,
            .active_font_family = app.gpa.dupe(u8, spec.normal) catch null,
            .active_font_size = init_pt,
            .renderer = .{ .gpa = app.gpa, .gpu = gpu },
            .surface = surface,
            .xdg_surface = xdg_surface,
            .toplevel = toplevel,
            .workspace = try mux.Workspace.init(app.gpa, 1),
            .logical_w = width,
            .logical_h = height,
            .opacity = cfg.opacity,
            .blur = cfg.blur,
            .timer_lower = try wl_util.createTimerFd(),
            .timer_upper = try wl_util.createTimerFd(),
            .blink_fd = try wl_util.createTimerFd(),
            .session_name = sname_dup,
            .client_fd = client_fd,
            .child_spawn_ns = pre_spawn_ns,
        };
        var surface_inited = false;
        errdefer {
            if (surface_inited) {
                w.teardownDisplay();
                w.workspace.deinit();
                if (w.session_name) |sn| app.gpa.free(sn);
                app.gpa.destroy(w);
            }
        }

        // Send initial Wayland surface commit before spawning/initializing the pane so the compositor
        // prepares xdg_surface.configure in parallel with shell startup.
        const win_title = if (prof) |pr| (pr.title orelse cfg.title) else cfg.title;
        try app.initWindowSurface(w, win_title);
        surface_inited = true;
        _ = c.wl_display_flush(app.display);

        const pty_to_use = pty_owned;
        pty_owned = null;
        const prof_env: []const [2][]const u8 = if (prof) |pr| pr.env else &.{};
        const p = try w.spawnPaneInternal(argv, cwd, raw_env, prof_env, cfg.cols, cfg.lines, pty_to_use);
        w.workspace.show_single_tab_bar = (cfg.modules.mux.show_tab_bar == .always);
        w.workspace.tabs.items[0].root.leaf = p.id;
        w.workspace.tabs.items[0].active_pane = p.id;
        if (prof) |pr| w.applyProfileToPane(p, pr, 0);
        if (cfg.modules.theme.mode == .auto) if (app.system_is_dark) |sd| {
            var tfx: appmod.Effects = .{};
            p.lock();
            p.state.setTheme(sd, &tfx);
            p.unlock();
            if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
        };
        p.rect = .{ .x = 0, .y = 0, .w = @intCast(width), .h = @intCast(height) };

        try app.windows.append(app.gpa, w);
        if (app.focused_win == null) app.focused_win = w;
        return w;
    }

    pub fn detachWindow(app: *WaylandApp, w: *Window) void {
        if (w.session_name == null or w.panes.items.len == 0) return;
        for (app.windows.items, 0..) |item, idx| {
            if (item == w) {
                _ = app.windows.swapRemove(idx);
                break;
            }
        }
        if (app.focused_win == w) app.focused_win = if (app.windows.items.len > 0) app.windows.items[0] else null;
        if (app.pointer_win == w) app.pointer_win = null;
        if (app.dnd_win == w) app.dnd_win = null;
        var ds = w.detachIntoSession();
        app.detached_sessions.append(app.gpa, ds) catch {
            ds.destroy(app.gpa);
        };
    }

    pub fn attachDetachedSession(app: *WaylandApp, idx: usize, client_fd: linux.fd_t) !*Window {
        var ds = app.detached_sessions.orderedRemove(idx);
        errdefer ds.destroy(app.gpa);

        var cfg = app.base_cfg;
        cfg.opacity = ds.opacity;
        cfg.blur = ds.blur;
        const ap_font_size = if (ds.panes.items.len > 0) ds.panes.items[0].state.font_size else cfg.font_size;
        const spec = wl_window.fontSpec(&cfg);
        const font = try Font.acquireSpec(&app.font_cache, spec, ap_font_size * 96.0 / 72.0, cfg.modules.ligatures.enabled, cfg.modules.color_emoji.enabled);

        const surface = c.wl_compositor_create_surface(app.compositor.?) orelse return error.Surface;
        const xdg_surface = c.xdg_wm_base_get_xdg_surface(app.wm_base.?, surface) orelse return error.XdgSurface;
        const toplevel = c.xdg_surface_get_toplevel(xdg_surface) orelse return error.Toplevel;

        var gpu = try LinuxGpu.init(app.gpa, cfg.renderer, app.display, surface, app.shm.?, ds.logical_w, ds.logical_h, app.opts.log_render_timer);
        gpu.setGammaBlending(cfg.modules.renderer.gamma_blending);
        gpu.setTextContrast(cfg.font_contrast);

        const w = try app.gpa.create(Window);
        w.* = .{
            .app = app,
            .gpa = app.gpa,
            .cfg = cfg,
            .font = font,
            .active_font_family = app.gpa.dupe(u8, spec.normal) catch null,
            .active_font_size = ap_font_size,
            .renderer = .{ .gpa = app.gpa, .gpu = gpu },
            .surface = surface,
            .xdg_surface = xdg_surface,
            .toplevel = toplevel,
            .workspace = ds.workspace,
            .panes = ds.panes,
            .next_pane_id = ds.next_pane_id,
            .logical_w = ds.logical_w,
            .logical_h = ds.logical_h,
            .opacity = ds.opacity,
            .blur = ds.blur,
            .runs_command = ds.runs_command,
            .timer_lower = try wl_util.createTimerFd(),
            .timer_upper = try wl_util.createTimerFd(),
            .blink_fd = try wl_util.createTimerFd(),
            .session_name = ds.name,
            .client_fd = client_fd,
        };
        w.workspace.show_single_tab_bar = (cfg.modules.mux.show_tab_bar == .always);
        for (w.panes.items) |p| p.win = w;

        const ap = w.activePane();
        const title = if (cfg.dynamic_title and ap.state.term.title.items.len > 0) ap.state.term.title.items else cfg.title;
        try app.initWindowSurface(w, title);
        try app.windows.append(app.gpa, w);
        if (app.focused_win == null) app.focused_win = w;
        w.relayout();
        return w;
    }

    pub fn attachOrCreateSession(app: *WaylandApp, name: []const u8, argv: []const []const u8, cwd: ?[]const u8, raw_env: ?[]const []const u8, client_fd: linux.fd_t) !*Window {
        for (app.detached_sessions.items, 0..) |ds, idx| {
            if (std.mem.eql(u8, ds.name, name)) {
                return try app.attachDetachedSession(idx, client_fd);
            }
        }
        for (app.windows.items) |w| {
            if (w.session_name) |sn| if (std.mem.eql(u8, sn, name)) {
                app.detachWindow(w);
                if (app.detached_sessions.items.len > 0) {
                    return try app.attachDetachedSession(app.detached_sessions.items.len - 1, client_fd);
                }
                break;
            };
        }
        return try app.createWindow(argv, cwd, raw_env, client_fd, name);
    }

    pub fn refreshConfigWatch(app: *WaylandApp, imports: []const []const u8) void {
        if (!app.base_cfg.live_reload) {
            app.config_watch.clear();
            return;
        }
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(app.gpa);
        all.append(app.gpa, app.cfg_path) catch return;
        all.appendSlice(app.gpa, imports) catch return;
        app.config_watch.updatePaths(all.items);
    }

    fn syncGlobalModules(app: *WaylandApp, cfg: *const config.Config) void {
        app.font_cache.enabled = cfg.modules.font_cache.enabled;
        app.font_cache.max_idle_fonts = cfg.modules.font_cache.max_idle_fonts;
        app.font_cache.max_cached_glyphs = cfg.modules.font_cache.max_cached_glyphs;

        if (cfg.modules.primary_selection.enabled) {
            if (app.prim_dev == null) if (app.prim_mgr) |pm| if (app.seat) |seat| {
                app.prim_dev = c.zwp_primary_selection_device_manager_v1_get_device(pm, seat);
                if (app.prim_dev) |pd| _ = c.zwp_primary_selection_device_v1_add_listener(pd, &wl_clipboard.prim_device_listener, app);
            };
        } else if (app.prim_src) |ps| {
            c.zwp_primary_selection_source_v1_destroy(ps);
            app.prim_src = null;
        }

        if (cfg.modules.ime.enabled) {
            if (app.text_input == null) if (app.text_input_mgr) |tm| if (app.seat) |seat| {
                app.text_input = c.zwp_text_input_manager_v3_get_text_input(tm, seat);
                if (app.text_input) |ti| {
                    _ = c.zwp_text_input_v3_add_listener(ti, &wl_input.text_input_listener, app);
                    if (app.focused_win != null) {
                        c.zwp_text_input_v3_enable(ti);
                        c.zwp_text_input_v3_commit(ti);
                    }
                }
            };
        } else {
            app.ime_preedit.clearRetainingCapacity();
            app.ime_pending_preedit.clearRetainingCapacity();
            app.ime_pending_commit.clearRetainingCapacity();
            if (app.text_input) |ti| {
                c.zwp_text_input_v3_disable(ti);
                c.zwp_text_input_v3_commit(ti);
            }
        }

        const want_portal = cfg.modules.theme.enabled and cfg.modules.theme.mode == .auto;
        if (want_portal) {
            if (!app.portal_theme.active()) {
                if (app.portal_theme.start(app.gpa, app.env)) {
                    wl_util.epollAdd(app.epfd, app.portal_theme.fd);
                }
            }
        } else if (app.portal_theme.active()) {
            wl_util.epollDel(app.epfd, app.portal_theme.fd);
            app.portal_theme.stop();
        }
    }

    fn applySystemTheme(app: *WaylandApp, is_dark: bool) void {
        app.system_is_dark = is_dark;
        for (app.windows.items) |w| {
            if (w.cfg.modules.theme.mode != .auto) continue;
            for (w.panes.items) |p| {
                var tfx: appmod.Effects = .{};
                p.lock();
                p.state.setTheme(is_dark, &tfx);
                p.unlock();
                if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
            }
            w.renderer.cache_valid = false;
            w.scheduleRender();
        }
        for (app.detached_sessions.items) |*ds| {
            if (ds.cfg.modules.theme.mode != .auto) continue;
            for (ds.panes.items) |p| {
                var tfx: appmod.Effects = .{};
                p.lock();
                p.state.setTheme(is_dark, &tfx);
                p.unlock();
                if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
            }
        }
    }

    pub fn reloadConfig(app: *WaylandApp) bool {
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        const sys: config.System = .{ .io = app.io, .env = app.env };
        const loaded = config.loadWithImports(arena.allocator(), sys, app.cfg_path) catch |err| {
            std.log.err("config reload failed, keeping previous configuration: {t}", .{err});
            arena.deinit();
            return false;
        };
        const cfg = loaded.cfg;
        const old_theme_mode = app.base_cfg.modules.theme.mode;
        const old = app.cfg_arena;
        app.cfg_arena = arena;
        app.base_cfg = cfg;
        app.syncGlobalModules(&cfg);

        for (app.windows.items) |w| {
            const old_font_size = w.cfg.font_size;
            const old_frac = w.cfg.modules.fractional_scale.enabled;
            const size_changed = cfg.font_size != old_font_size;

            w.cfg = cfg;
            w.workspace.show_single_tab_bar = (cfg.modules.mux.show_tab_bar == .always) or w.broadcast_input;
            w.opacity = cfg.opacity;
            w.blur = cfg.blur;
            w.renderer.gpu.setGammaBlending(cfg.modules.renderer.gamma_blending);
            w.renderer.gpu.setTextContrast(cfg.font_contrast);

            if (cfg.modules.fractional_scale.enabled) {
                if (w.frac_scale == null) if (app.frac_mgr) |fm| {
                    w.frac_scale = c.wp_fractional_scale_manager_v1_get_fractional_scale(fm, w.surface);
                    if (w.frac_scale) |fs| _ = c.wp_fractional_scale_v1_add_listener(fs, &wl_window.frac_scale_listener, w);
                };
                if (w.viewport == null) if (app.viewporter) |vp_mgr| {
                    w.viewport = c.wp_viewporter_get_viewport(vp_mgr, w.surface);
                };
            }

            if (w.decoration) |d| {
                const mode: u32 = if (cfg.decorations == .none)
                    c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE
                else
                    c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE;
                c.zxdg_toplevel_decoration_v1_set_mode(d, mode);
            }
            w.blink_paused = false;
            if (cfg.cursor.blink) {
                const iv = @as(u64, cfg.blink_interval) * 1_000_000;
                wl_util.setTimerNs(w.blink_fd, iv, iv);
            } else {
                wl_util.disarmTimer(w.blink_fd);
            }

            for (w.panes.items) |p| {
                var tfx: appmod.Effects = .{};
                p.lock();
                p.state.cfg = cfg;
                if (size_changed) p.state.font_size = cfg.font_size;
                p.state.dark_palette = cfg.colors;
                p.state.light_palette = cfg.colors_light orelse core.palette.lightDefault();
                p.state.syncModules();
                const want_dark = if (cfg.modules.theme.mode == .auto)
                    (app.system_is_dark orelse p.state.term.is_dark)
                else if (cfg.modules.theme.mode != old_theme_mode)
                    cfg.modules.theme.mode == .dark
                else
                    p.state.term.is_dark;
                p.state.setTheme(want_dark, &tfx);
                if (!cfg.cursor.blink) p.state.cursor_on = true;
                p.unlock();
                if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
            }

            const ap = w.activePane();
            if (!cfg.dynamic_title or ap.state.term.title.items.len == 0) {
                if (w.gpa.dupeSentinel(u8, cfg.title, 0) catch null) |tz| {
                    defer w.gpa.free(tz);
                    c.xdg_toplevel_set_title(w.toplevel, tz.ptr);
                }
            }

            w.updateSurfaceOpacity();
            const target_pt = if (size_changed) cfg.font_size else ap.state.font_size;
            w.reloadFontForScale(target_pt);
            if (cfg.modules.fractional_scale.enabled != old_frac) {
                w.applyResize(w.logical_w, w.logical_h);
            }
        }
        for (app.detached_sessions.items) |*ds| {
            const size_changed = cfg.font_size != ds.cfg.font_size;
            ds.cfg = cfg;
            ds.opacity = cfg.opacity;
            ds.blur = cfg.blur;
            ds.workspace.show_single_tab_bar = (cfg.modules.mux.show_tab_bar == .always);
            for (ds.panes.items) |p| {
                var tfx: appmod.Effects = .{};
                p.lock();
                p.state.cfg = cfg;
                if (size_changed) p.state.font_size = cfg.font_size;
                p.state.dark_palette = cfg.colors;
                p.state.light_palette = cfg.colors_light orelse core.palette.lightDefault();
                p.state.syncModules();
                const want_dark = if (cfg.modules.theme.mode == .auto)
                    (app.system_is_dark orelse p.state.term.is_dark)
                else if (cfg.modules.theme.mode != old_theme_mode)
                    cfg.modules.theme.mode == .dark
                else
                    p.state.term.is_dark;
                p.state.setTheme(want_dark, &tfx);
                if (!cfg.cursor.blink) p.state.cursor_on = true;
                p.unlock();
                if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
            }
        }
        app.refreshConfigWatch(loaded.imports);
        old.deinit();
        return true;
    }

    fn ensureCursorTheme(app: *WaylandApp) void {
        if (app.cursor_theme_loaded) return;
        app.cursor_theme_loaded = true;
        const shm = app.shm orelse return;
        const comp = app.compositor orelse return;
        app.cursor_theme = c.wl_cursor_theme_load(null, 24, shm);
        if (app.cursor_theme) |ct| {
            app.cursor_text = c.wl_cursor_theme_get_cursor(ct, "xterm") orelse c.wl_cursor_theme_get_cursor(ct, "left_ptr");
            app.cursor_hand = c.wl_cursor_theme_get_cursor(ct, "hand2") orelse c.wl_cursor_theme_get_cursor(ct, "pointer") orelse app.cursor_text;
            app.cursor_ew = c.wl_cursor_theme_get_cursor(ct, "ew-resize") orelse c.wl_cursor_theme_get_cursor(ct, "col-resize") orelse c.wl_cursor_theme_get_cursor(ct, "sb_h_double_arrow") orelse app.cursor_text;
            app.cursor_ns = c.wl_cursor_theme_get_cursor(ct, "ns-resize") orelse c.wl_cursor_theme_get_cursor(ct, "row-resize") orelse c.wl_cursor_theme_get_cursor(ct, "sb_v_double_arrow") orelse app.cursor_text;
            app.cursor_grab = c.wl_cursor_theme_get_cursor(ct, "grabbing") orelse c.wl_cursor_theme_get_cursor(ct, "grab") orelse c.wl_cursor_theme_get_cursor(ct, "fleur") orelse app.cursor_hand;
        }
        app.cursor_surface = c.wl_compositor_create_surface(comp);
    }

    pub fn hidePointer(app: *WaylandApp) void {
        const ptr = app.pointer orelse return;
        c.wl_pointer_set_cursor(ptr, app.pointer_serial, null, 0, 0);
        app.pointer_hidden = true;
    }

    pub fn setPointerShape(app: *WaylandApp, shape: PointerShape, force: bool) void {
        if (!force and !app.pointer_hidden and app.pointer_shape == shape) return;
        const ptr = app.pointer orelse return;
        if (app.cursor_shape_mgr) |mgr| {
            if (app.cursor_shape_dev == null) {
                app.cursor_shape_dev = c.wp_cursor_shape_manager_v1_get_pointer(mgr, ptr);
            }
            if (app.cursor_shape_dev) |dev| {
                const shape_id: u32 = switch (shape) {
                    .text => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_TEXT,
                    .hand => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_POINTER,
                    .resize_ew => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_EW_RESIZE,
                    .resize_ns => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_NS_RESIZE,
                    .grab => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_GRABBING,
                };
                c.wp_cursor_shape_device_v1_set_shape(dev, app.pointer_serial, shape_id);
                app.pointer_shape = shape;
                app.pointer_hidden = false;
                return;
            }
        }
        app.ensureCursorTheme();
        const cur = (switch (shape) {
            .text => app.cursor_text,
            .hand => app.cursor_hand,
            .resize_ew => app.cursor_ew,
            .resize_ns => app.cursor_ns,
            .grab => app.cursor_grab,
        }) orelse return;
        const cs = app.cursor_surface orelse return;
        const img = cur.*.images[0];
        c.wl_pointer_set_cursor(ptr, app.pointer_serial, cs, @intCast(img.*.hotspot_x), @intCast(img.*.hotspot_y));
        c.wl_surface_attach(cs, c.wl_cursor_image_get_buffer(img), 0, 0);
        c.wl_surface_damage_buffer(cs, 0, 0, @intCast(img.*.width), @intCast(img.*.height));
        c.wl_surface_commit(cs);
        app.pointer_shape = shape;
        app.pointer_hidden = false;
    }

    const ActivationCtx = struct {
        gpa: std.mem.Allocator,
        token: ?[]u8 = null,
    };

    fn onActivationTokenDone(data: ?*anyopaque, _: ?*c.xdg_activation_token_v1, token_c: [*c]const u8) callconv(.c) void {
        const ctx: *ActivationCtx = @ptrCast(@alignCast(data.?));
        if (token_c == null) return;
        const span = std.mem.span(token_c);
        if (span.len == 0) return;
        ctx.token = ctx.gpa.dupe(u8, span) catch null;
    }

    const activation_token_listener = c.xdg_activation_token_v1_listener{
        .done = onActivationTokenDone,
    };

    fn requestActivationToken(app: *WaylandApp) ?[]u8 {
        const act = app.activation orelse return null;
        const tok_obj = c.xdg_activation_v1_get_activation_token(act) orelse return null;
        defer c.xdg_activation_token_v1_destroy(tok_obj);
        var ctx: ActivationCtx = .{ .gpa = app.gpa };
        _ = c.xdg_activation_token_v1_add_listener(tok_obj, &activation_token_listener, &ctx);
        if (app.seat) |seat| {
            c.xdg_activation_token_v1_set_serial(tok_obj, app.seat_serial, seat);
        }
        if (app.focused_win) |fw| {
            c.xdg_activation_token_v1_set_surface(tok_obj, fw.surface);
        }
        c.xdg_activation_token_v1_commit(tok_obj);
        _ = c.wl_display_roundtrip(app.display);
        return ctx.token;
    }

    fn activateFromEnv(app: *WaylandApp, w: *Window, raw_env: []const []const u8) void {
        const act = app.activation orelse return;
        for (raw_env) |kv| {
            if (std.mem.startsWith(u8, kv, "XDG_ACTIVATION_TOKEN=") and kv.len > "XDG_ACTIVATION_TOKEN=".len) {
                const tok = kv["XDG_ACTIVATION_TOKEN=".len..];
                const tok_z = app.gpa.dupeSentinel(u8, tok, 0) catch return;
                defer app.gpa.free(tok_z);
                c.xdg_activation_v1_activate(act, tok_z.ptr, w.surface);
                return;
            }
        }
    }

    pub fn openLink(app: *WaylandApp, uri: []const u8) void {
        if (!core.url.isAllowedScheme(uri)) return;
        if (app.requestActivationToken()) |tok| {
            defer app.gpa.free(tok);
            wl_util.spawnDetachedWithEnv(app.gpa, app.env, &.{.{ "XDG_ACTIVATION_TOKEN", tok }}, "xdg-open", &.{ "xdg-open", uri });
            return;
        }
        wl_util.spawnDetached(app.gpa, app.env, "xdg-open", &.{ "xdg-open", uri });
    }

    pub fn openPath(app: *WaylandApp, raw: []const u8) void {
        // Strip trailing :line[:col] when passing to xdg-open.
        var path = raw;
        if (std.mem.findScalar(u8, path, ':')) |ci| {
            if (ci + 1 < path.len and std.ascii.isDigit(path[ci + 1])) path = path[0..ci];
        }
        if (app.requestActivationToken()) |tok| {
            defer app.gpa.free(tok);
            wl_util.spawnDetachedWithEnv(app.gpa, app.env, &.{.{ "XDG_ACTIVATION_TOKEN", tok }}, "xdg-open", &.{ "xdg-open", path });
            return;
        }
        wl_util.spawnDetached(app.gpa, app.env, "xdg-open", &.{ "xdg-open", path });
    }

    pub fn sendNotification(app: *WaylandApp, title: []const u8, body: []const u8, urgency: u8) void {
        const u_str = switch (urgency) {
            0 => "low",
            2 => "critical",
            else => "normal",
        };
        const t_str = if (title.len > 0) title else "zterm";
        wl_util.spawnDetached(app.gpa, app.env, "notify-send", &.{ "notify-send", "-a", "zterm", "-u", u_str, "--", t_str, body });
    }

    pub fn setClipboard(app: *WaylandApp, text: []const u8) void {
        wl_clipboard.setClipboard(app, text);
    }

    pub fn setPrimary(app: *WaylandApp, text: []const u8) void {
        wl_clipboard.setPrimary(app, text);
    }

    pub fn requestPaste(app: *WaylandApp, w: *Window, p: *Pane, use_primary: bool) void {
        wl_clipboard.requestPaste(app, w, p, use_primary);
    }

    pub fn handleMsg(app: *WaylandApp, fd: linux.fd_t, argv: []const []const u8) void {
        if (argv.len == 0) return server.sendMsgReply(fd, false, "missing command");
        const cmd = argv[0];
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(app.gpa);

        if (std.mem.eql(u8, cmd, "ls")) {
            for (app.windows.items, 0..) |w, wi| {
                const ap = w.activePane();
                const line = if (w.session_name) |sn|
                    std.fmt.allocPrint(app.gpa, "win {d}: tabs={d} active_tab={d} panes={d} active_pane={d} title={s} session={s}\n", .{
                        wi, w.workspace.tabs.items.len, w.workspace.active_tab, w.panes.items.len, ap.id, ap.state.term.title.items, sn,
                    }) catch break
                else
                    std.fmt.allocPrint(app.gpa, "win {d}: tabs={d} active_tab={d} panes={d} active_pane={d} title={s}\n", .{
                        wi, w.workspace.tabs.items.len, w.workspace.active_tab, w.panes.items.len, ap.id, ap.state.term.title.items,
                    }) catch break;
                defer app.gpa.free(line);
                out.appendSlice(app.gpa, line) catch {};
            }
            return server.sendMsgReply(fd, true, out.items);
        } else if (std.mem.eql(u8, cmd, "sessions") or std.mem.eql(u8, cmd, "ls-sessions")) {
            for (app.windows.items) |w| {
                const sn = w.session_name orelse continue;
                const line = std.fmt.allocPrint(app.gpa, "{s}: state=attached tabs={d} panes={d}\n", .{
                    sn, w.workspace.tabs.items.len, w.panes.items.len,
                }) catch break;
                defer app.gpa.free(line);
                out.appendSlice(app.gpa, line) catch {};
            }
            for (app.detached_sessions.items) |ds| {
                const line = std.fmt.allocPrint(app.gpa, "{s}: state=detached tabs={d} panes={d}\n", .{
                    ds.name, ds.workspace.tabs.items.len, ds.panes.items.len,
                }) catch break;
                defer app.gpa.free(line);
                out.appendSlice(app.gpa, line) catch {};
            }
            return server.sendMsgReply(fd, true, out.items);
        } else if (std.mem.eql(u8, cmd, "detach")) {
            if (!app.opts.server_mode) return server.sendMsgReply(fd, false, "detach requires --server mode");
            if (argv.len >= 2) {
                const name = argv[1];
                for (app.windows.items) |win| {
                    if (win.session_name) |sn| if (std.mem.eql(u8, sn, name)) {
                        app.detachWindow(win);
                        return server.sendMsgReply(fd, true, "ok");
                    };
                }
                for (app.detached_sessions.items) |ds| {
                    if (std.mem.eql(u8, ds.name, name)) return server.sendMsgReply(fd, true, "ok");
                }
                if (!server.isValidSessionName(name)) return server.sendMsgReply(fd, false, "invalid session name");
                const fw = app.focused_win orelse (if (app.windows.items.len > 0) app.windows.items[0] else return server.sendMsgReply(fd, false, "session not found"));
                if (fw.session_name == null) {
                    fw.session_name = app.gpa.dupe(u8, name) catch return server.sendMsgReply(fd, false, "oom");
                }
                app.detachWindow(fw);
                return server.sendMsgReply(fd, true, "ok");
            }
            const fw = app.focused_win orelse (if (app.windows.items.len > 0) app.windows.items[0] else return server.sendMsgReply(fd, false, "no window"));
            if (fw.session_name == null) return server.sendMsgReply(fd, false, "active window is not a named session (pass a session name)");
            app.detachWindow(fw);
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "attach")) {
            if (!app.opts.server_mode) return server.sendMsgReply(fd, false, "attach requires --server mode");
            if (argv.len < 2) return server.sendMsgReply(fd, false, "usage: attach <name>");
            const name = argv[1];
            for (app.detached_sessions.items, 0..) |ds, idx| {
                if (std.mem.eql(u8, ds.name, name)) {
                    _ = app.attachDetachedSession(idx, -1) catch return server.sendMsgReply(fd, false, "attach failed");
                    return server.sendMsgReply(fd, true, "ok");
                }
            }
            for (app.windows.items) |win| {
                if (win.session_name) |sn| if (std.mem.eql(u8, sn, name)) return server.sendMsgReply(fd, true, "ok");
            }
            return server.sendMsgReply(fd, false, "session not found");
        } else if (std.mem.eql(u8, cmd, "kill-session")) {
            if (argv.len < 2) return server.sendMsgReply(fd, false, "usage: kill-session <name>");
            const name = argv[1];
            for (app.detached_sessions.items, 0..) |ds, idx| {
                if (std.mem.eql(u8, ds.name, name)) {
                    var rem = app.detached_sessions.orderedRemove(idx);
                    rem.destroy(app.gpa);
                    return server.sendMsgReply(fd, true, "ok");
                }
            }
            for (app.windows.items, 0..) |win, idx| {
                if (win.session_name) |sn| if (std.mem.eql(u8, sn, name)) {
                    if (app.focused_win == win) app.focused_win = null;
                    if (app.pointer_win == win) app.pointer_win = null;
                    _ = app.windows.swapRemove(idx);
                    win.destroy();
                    return server.sendMsgReply(fd, true, "ok");
                };
            }
            return server.sendMsgReply(fd, false, "session not found");
        } else if (std.mem.eql(u8, cmd, "themes")) {
            var t_arena = std.heap.ArenaAllocator.init(app.gpa);
            defer t_arena.deinit();
            const sys: config.System = .{ .io = app.io, .env = app.env };
            const list = config.themes.listThemes(t_arena.allocator(), sys) catch return server.sendMsgReply(fd, false, "failed to list themes");
            for (list) |t| {
                const line = std.fmt.allocPrint(app.gpa, "{s}\t{s}\t{s}\n", .{
                    t.name,
                    if (t.is_dark) "dark" else "light",
                    if (t.builtin) "builtin" else "user",
                }) catch break;
                defer app.gpa.free(line);
                out.appendSlice(app.gpa, line) catch {};
            }
            return server.sendMsgReply(fd, true, out.items);
        } else if (std.mem.eql(u8, cmd, "install-theme")) {
            if (argv.len < 2) return server.sendMsgReply(fd, false, "usage: install-theme <path> [name]");
            var t_arena = std.heap.ArenaAllocator.init(app.gpa);
            defer t_arena.deinit();
            const sys: config.System = .{ .io = app.io, .env = app.env };
            const name_ov: ?[]const u8 = if (argv.len >= 3) argv[2] else null;
            var rep: config.validate.Report = .{};
            defer rep.deinit(app.gpa);
            const dst = config.themes.installTheme(app.gpa, t_arena.allocator(), sys, argv[1], name_ov, &rep) catch |err| {
                if (!rep.ok()) {
                    const body = rep.formatAlloc(app.gpa) catch "invalid theme";
                    defer if (body.ptr != "invalid theme".ptr) app.gpa.free(body);
                    return server.sendMsgReply(fd, false, body);
                }
                const msg = std.fmt.allocPrint(app.gpa, "install-theme failed: {t}", .{err}) catch "install-theme failed";
                defer if (msg.ptr != "install-theme failed".ptr) app.gpa.free(msg);
                return server.sendMsgReply(fd, false, msg);
            };
            return server.sendMsgReply(fd, true, dst);
        } else if (std.mem.eql(u8, cmd, "profiles")) {
            for (app.base_cfg.profiles) |pr| {
                const line = std.fmt.allocPrint(app.gpa, "{s}\t{s}\t{s}\n", .{
                    pr.name,
                    pr.title orelse "",
                    pr.cwd orelse "",
                }) catch break;
                defer app.gpa.free(line);
                out.appendSlice(app.gpa, line) catch {};
            }
            return server.sendMsgReply(fd, true, out.items);
        } else if (std.mem.eql(u8, cmd, "new-window")) {
            var prof_name: ?[]const u8 = null;
            var cwd_ov: ?[]const u8 = null;
            var rest = if (argv.len > 1) argv[1..] else &.{};
            while (rest.len > 0) {
                if (std.mem.startsWith(u8, rest[0], "--profile=")) {
                    prof_name = rest[0]["--profile=".len..];
                    rest = rest[1..];
                } else if (std.mem.eql(u8, rest[0], "--profile") and rest.len >= 2) {
                    prof_name = rest[1];
                    rest = rest[2..];
                } else if (std.mem.startsWith(u8, rest[0], "--cwd=")) {
                    cwd_ov = rest[0]["--cwd=".len..];
                    rest = rest[1..];
                } else if ((std.mem.eql(u8, rest[0], "--cwd") or std.mem.eql(u8, rest[0], "-d")) and rest.len >= 2) {
                    cwd_ov = rest[1];
                    rest = rest[2..];
                } else if (std.mem.eql(u8, rest[0], "--")) {
                    rest = rest[1..];
                    break;
                } else break;
            }
            if (prof_name) |pn| {
                const pr = app.base_cfg.findProfile(pn) orelse return server.sendMsgReply(fd, false, "unknown profile");
                const w = app.createWindowWithProfile(pr, if (rest.len > 0) rest else null, cwd_ov, null, -1, null) catch return server.sendMsgReply(fd, false, "spawn failed");
                w.runs_command = rest.len > 0;
            } else {
                const wargv: []const []const u8 = if (rest.len > 0) rest else app.base_cfg.shell;
                const w = app.createWindow(wargv, cwd_ov orelse app.base_cfg.cwd, null, -1, null) catch return server.sendMsgReply(fd, false, "spawn failed");
                w.runs_command = rest.len > 0;
            }
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "reload-config")) {
            if (app.reloadConfig()) return server.sendMsgReply(fd, true, "ok");
            return server.sendMsgReply(fd, false, "reload failed");
        } else if (std.mem.eql(u8, cmd, "notify")) {
            const title = if (argv.len > 1) argv[1] else "zterm";
            const body = if (argv.len > 2) argv[2] else "";
            app.sendNotification(title, body, 1);
            return server.sendMsgReply(fd, true, "ok");
        }

        const w = app.focused_win orelse (if (app.windows.items.len > 0) app.windows.items[0] else return server.sendMsgReply(fd, false, "no window"));
        const p = w.activePane();

        if (std.mem.eql(u8, cmd, "new-tab")) {
            var prof_name: ?[]const u8 = null;
            var cwd_ov: ?[]const u8 = null;
            var rest = if (argv.len > 1) argv[1..] else &.{};
            while (rest.len > 0) {
                if (std.mem.startsWith(u8, rest[0], "--profile=")) {
                    prof_name = rest[0]["--profile=".len..];
                    rest = rest[1..];
                } else if (std.mem.eql(u8, rest[0], "--profile") and rest.len >= 2) {
                    prof_name = rest[1];
                    rest = rest[2..];
                } else if (std.mem.startsWith(u8, rest[0], "--cwd=")) {
                    cwd_ov = rest[0]["--cwd=".len..];
                    rest = rest[1..];
                } else if ((std.mem.eql(u8, rest[0], "--cwd") or std.mem.eql(u8, rest[0], "-d")) and rest.len >= 2) {
                    cwd_ov = rest[1];
                    rest = rest[2..];
                } else if (std.mem.eql(u8, rest[0], "--")) {
                    rest = rest[1..];
                    break;
                } else break;
            }
            if (prof_name) |pn| {
                const pr = app.base_cfg.findProfile(pn) orelse return server.sendMsgReply(fd, false, "unknown profile");
                w.newTabWithProfileAndCwd(pr, if (rest.len > 0) rest else null, cwd_ov);
            } else {
                w.newTabWithCwd(if (rest.len > 0) rest else null, cwd_ov);
            }
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "split")) {
            var dir: mux.SplitDir = .horizontal;
            var cwd_ov: ?[]const u8 = null;
            var rest = if (argv.len > 1) argv[1..] else &.{};
            while (rest.len > 0) {
                if (std.mem.startsWith(u8, rest[0], "--cwd=")) {
                    cwd_ov = rest[0]["--cwd=".len..];
                    rest = rest[1..];
                } else if ((std.mem.eql(u8, rest[0], "--cwd") or std.mem.eql(u8, rest[0], "-d")) and rest.len >= 2) {
                    cwd_ov = rest[1];
                    rest = rest[2..];
                } else if (std.mem.eql(u8, rest[0], "vertical")) {
                    dir = .vertical;
                    rest = rest[1..];
                } else if (std.mem.eql(u8, rest[0], "horizontal")) {
                    dir = .horizontal;
                    rest = rest[1..];
                } else {
                    rest = rest[1..];
                }
            }
            w.splitPaneWithCwd(dir, cwd_ov);
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "resize-pane")) {
            if (argv.len < 2) return server.sendMsgReply(fd, false, "usage: resize-pane <left|right|up|down> [step]");
            const dir: mux.FocusDir = if (std.mem.eql(u8, argv[1], "left"))
                .left
            else if (std.mem.eql(u8, argv[1], "right"))
                .right
            else if (std.mem.eql(u8, argv[1], "up"))
                .up
            else if (std.mem.eql(u8, argv[1], "down"))
                .down
            else
                return server.sendMsgReply(fd, false, "expected left|right|up|down");
            const step: f32 = if (argv.len >= 3) (std.fmt.parseFloat(f32, argv[2]) catch return server.sendMsgReply(fd, false, "bad step")) else 0.05;
            if (w.workspace.resizeActivePane(dir, std.math.clamp(step, 0.01, 0.45))) w.relayout();
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "tabs")) {
            for (w.workspace.tabs.items, 0..) |tab, ti| {
                const tp = w.findPane(tab.active_pane);
                const title = tab.title orelse if (tp) |pane| (if (pane.state.term.title.items.len > 0) pane.state.term.title.items else "shell") else "shell";
                const line = std.fmt.allocPrint(app.gpa, "{d}: active={d} pinned={d} title={s}\n", .{
                    ti, @intFromBool(ti == w.workspace.active_tab), @intFromBool(tab.pinned), title,
                }) catch break;
                defer app.gpa.free(line);
                out.appendSlice(app.gpa, line) catch {};
            }
            return server.sendMsgReply(fd, true, out.items);
        } else if (std.mem.eql(u8, cmd, "rename-tab")) {
            var title_buf: std.ArrayList(u8) = .empty;
            defer title_buf.deinit(app.gpa);
            for (argv[1..], 0..) |part, idx| {
                if (idx > 0) title_buf.append(app.gpa, ' ') catch {};
                title_buf.appendSlice(app.gpa, part) catch {};
            }
            w.workspace.renameTab(w.workspace.active_tab, title_buf.items) catch return server.sendMsgReply(fd, false, "rename failed");
            w.relayout();
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "pin-tab")) {
            const idx = w.workspace.active_tab;
            if (argv.len < 2 or std.mem.eql(u8, argv[1], "toggle")) {
                _ = w.workspace.togglePinTab(idx);
            } else if (std.mem.eql(u8, argv[1], "on")) {
                _ = w.workspace.setTabPinned(idx, true);
            } else if (std.mem.eql(u8, argv[1], "off")) {
                _ = w.workspace.setTabPinned(idx, false);
            } else {
                return server.sendMsgReply(fd, false, "expected on|off|toggle");
            }
            w.relayout();
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "move-tab")) {
            if (argv.len < 2) return server.sendMsgReply(fd, false, "usage: move-tab <left|right|index>");
            if (std.mem.eql(u8, argv[1], "left")) {
                _ = w.workspace.moveActiveTab(-1);
            } else if (std.mem.eql(u8, argv[1], "right")) {
                _ = w.workspace.moveActiveTab(1);
            } else {
                const target = std.fmt.parseInt(usize, argv[1], 10) catch return server.sendMsgReply(fd, false, "expected left|right|index");
                _ = w.workspace.moveTab(w.workspace.active_tab, target);
            }
            w.scheduleRender();
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "broadcast")) {
            if (argv.len < 2) {
                return server.sendMsgReply(fd, true, if (w.broadcast_input) "on" else "off");
            }
            if (std.mem.eql(u8, argv[1], "on")) {
                w.setBroadcastInput(true);
            } else if (std.mem.eql(u8, argv[1], "off")) {
                w.setBroadcastInput(false);
            } else if (std.mem.eql(u8, argv[1], "toggle")) {
                w.setBroadcastInput(!w.broadcast_input);
            } else {
                return server.sendMsgReply(fd, false, "expected on|off|toggle");
            }
            return server.sendMsgReply(fd, true, if (w.broadcast_input) "on" else "off");
        } else if (std.mem.eql(u8, cmd, "close-pane")) {
            w.closePane(p, true);
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "set-theme")) {
            const name = if (argv.len > 1) argv[1] else "dark";
            if (std.mem.eql(u8, name, "auto")) {
                w.cfg.modules.theme.mode = .auto;
                app.base_cfg.modules.theme.mode = .auto;
                app.syncGlobalModules(&app.base_cfg);
                if (app.system_is_dark) |sd| app.applySystemTheme(sd);
                return server.sendMsgReply(fd, true, "ok");
            }
            if (std.mem.eql(u8, name, "dark") or std.mem.eql(u8, name, "light")) {
                const want_dark = std.mem.eql(u8, name, "dark");
                for (w.panes.items) |pane| {
                    var tfx: appmod.Effects = .{};
                    pane.lock();
                    pane.state.setTheme(want_dark, &tfx);
                    pane.unlock();
                    if (tfx.write_len > 0) pane.pty.write(tfx.writeSlice());
                }
                w.scheduleRender();
                return server.sendMsgReply(fd, true, "ok");
            }
            var t_arena = std.heap.ArenaAllocator.init(app.gpa);
            defer t_arena.deinit();
            const sys: config.System = .{ .io = app.io, .env = app.env };
            const entry = config.themes.resolveTheme(t_arena.allocator(), sys, name) orelse return server.sendMsgReply(fd, false, "unknown theme");
            w.applyThemeEntry(entry, true);
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "config-editor")) {
            const sub = if (argv.len >= 2) argv[1] else "open";
            if (std.mem.eql(u8, sub, "open")) {
                w.openConfigEditor();
                return server.sendMsgReply(fd, true, "ok");
            } else if (std.mem.eql(u8, sub, "close") or std.mem.eql(u8, sub, "cancel")) {
                w.revertConfigEditor(true);
                return server.sendMsgReply(fd, true, "ok");
            } else if (std.mem.eql(u8, sub, "revert")) {
                p.lock();
                p.state.editor.revertAll(w.gpa);
                p.unlock();
                w.revertConfigEditor(false);
                return server.sendMsgReply(fd, true, "ok");
            } else if (std.mem.eql(u8, sub, "validate")) {
                if (w.validateConfigEditor()) return server.sendMsgReply(fd, true, "ok");
                p.lock();
                const err_txt = w.gpa.dupe(u8, p.state.editor.statusText()) catch "invalid";
                p.unlock();
                defer if (err_txt.ptr != "invalid".ptr) w.gpa.free(err_txt);
                return server.sendMsgReply(fd, false, err_txt);
            } else if (std.mem.eql(u8, sub, "save")) {
                if (w.saveConfigEditor()) {
                    p.lock();
                    p.state.editor.close();
                    p.unlock();
                    w.editor_saved_cfg = null;
                    w.editor_saved_panes.clearRetainingCapacity();
                    w.scheduleRender();
                    return server.sendMsgReply(fd, true, app.cfg_path);
                }
                p.lock();
                const err_txt = w.gpa.dupe(u8, p.state.editor.statusText()) catch "save failed";
                p.unlock();
                defer if (err_txt.ptr != "save failed".ptr) w.gpa.free(err_txt);
                return server.sendMsgReply(fd, false, err_txt);
            } else if (std.mem.eql(u8, sub, "status")) {
                p.lock();
                const line = std.fmt.allocPrint(app.gpa, "active={d} tab={s} modified={d} status={s}\n", .{
                    @intFromBool(p.state.editor.active),
                    appmod.config_editor.category_labels[@intFromEnum(p.state.editor.category)],
                    p.state.editor.dirtyCount(),
                    p.state.editor.statusText(),
                }) catch {
                    p.unlock();
                    return server.sendMsgReply(fd, false, "oom");
                };
                p.unlock();
                defer app.gpa.free(line);
                return server.sendMsgReply(fd, true, line);
            } else if (std.mem.eql(u8, sub, "set")) {
                if (argv.len < 4) return server.sendMsgReply(fd, false, "usage: config-editor set <key> <value>");
                p.lock();
                const was_active = p.state.editor.active;
                p.unlock();
                if (!was_active) w.openConfigEditor();
                p.lock();
                p.state.editor.setFieldByKey(w.gpa, argv[2], argv[3]) catch |err| {
                    p.unlock();
                    const msg = switch (err) {
                        error.UnknownKey => "unknown key",
                        error.InvalidValue => "invalid value",
                        else => "failed",
                    };
                    return server.sendMsgReply(fd, false, msg);
                };
                p.unlock();
                w.previewConfigEditor();
                return server.sendMsgReply(fd, true, "ok");
            } else {
                return server.sendMsgReply(fd, false, "usage: config-editor open|close|cancel|revert|validate|save|status|set <k> <v>");
            }
        } else if (std.mem.eql(u8, cmd, "set-font-size")) {
            if (argv.len < 2) return server.sendMsgReply(fd, false, "usage: set-font-size <pt>");
            const sz = std.fmt.parseFloat(f32, argv[1]) catch return server.sendMsgReply(fd, false, "bad float");
            w.reloadFontForScale(sz);
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "font-rendering")) {
            if (argv.len == 1) {
                const line = std.fmt.allocPrint(app.gpa, "antialias={s} hinting={s} thickness={d:.2} contrast={d:.2} gamma_blending={s} cell={d}x{d}\n", .{
                    @tagName(w.cfg.font_antialias),
                    @tagName(w.cfg.font_hinting),
                    w.cfg.font_thickness,
                    w.cfg.font_contrast,
                    if (w.cfg.modules.renderer.gamma_blending) "on" else "off",
                    w.font.cell_w,
                    w.font.cell_h,
                }) catch return server.sendMsgReply(fd, false, "oom");
                defer app.gpa.free(line);
                return server.sendMsgReply(fd, true, line);
            }
            var next_aa = w.cfg.font_antialias;
            var next_hint = w.cfg.font_hinting;
            var next_thick = w.cfg.font_thickness;
            var next_contrast = w.cfg.font_contrast;
            var next_gamma = w.cfg.modules.renderer.gamma_blending;
            var reload_font = false;
            for (argv[1..]) |arg| {
                const eq = std.mem.findScalar(u8, arg, '=') orelse return server.sendMsgReply(fd, false, "expected key=value");
                const k = arg[0..eq];
                const val = arg[eq + 1 ..];
                if (std.mem.eql(u8, k, "antialias")) {
                    next_aa = std.meta.stringToEnum(config.FontAntialias, val) orelse return server.sendMsgReply(fd, false, "antialias must be lcd|grayscale|none");
                    reload_font = true;
                } else if (std.mem.eql(u8, k, "hinting")) {
                    next_hint = std.meta.stringToEnum(config.FontHinting, val) orelse return server.sendMsgReply(fd, false, "hinting must be none|slight|medium|full");
                    reload_font = true;
                } else if (std.mem.eql(u8, k, "thickness")) {
                    const f = std.fmt.parseFloat(f32, val) catch return server.sendMsgReply(fd, false, "bad thickness float");
                    if (std.math.isNan(f) or f < -1.0 or f > 2.0) return server.sendMsgReply(fd, false, "thickness must be in -1.0..2.0");
                    next_thick = f;
                    reload_font = true;
                } else if (std.mem.eql(u8, k, "contrast")) {
                    const f = std.fmt.parseFloat(f32, val) catch return server.sendMsgReply(fd, false, "bad contrast float");
                    if (std.math.isNan(f) or f < 0.1 or f > 4.0) return server.sendMsgReply(fd, false, "contrast must be in 0.1..4.0");
                    next_contrast = f;
                } else if (std.mem.eql(u8, k, "gamma_blending")) {
                    if (std.mem.eql(u8, val, "on") or std.mem.eql(u8, val, "true")) {
                        next_gamma = true;
                    } else if (std.mem.eql(u8, val, "off") or std.mem.eql(u8, val, "false")) {
                        next_gamma = false;
                    } else {
                        return server.sendMsgReply(fd, false, "gamma_blending must be on|off|true|false");
                    }
                } else {
                    return server.sendMsgReply(fd, false, "unknown key (expected antialias|hinting|thickness|contrast|gamma_blending)");
                }
            }
            w.cfg.font_antialias = next_aa;
            w.cfg.font_hinting = next_hint;
            w.cfg.font_thickness = next_thick;
            w.cfg.font_contrast = next_contrast;
            w.cfg.gamma_blending = next_gamma;
            w.cfg.modules.renderer.gamma_blending = next_gamma;
            w.renderer.gpu.setTextContrast(next_contrast);
            w.renderer.gpu.setGammaBlending(next_gamma);
            if (reload_font) {
                w.reloadFontForScale(p.state.font_size);
            } else {
                w.scheduleRender();
            }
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
            if (app.opts.log_latency) w.markKeySent();
            p.pty.write(argv[1]);
            w.scheduleRender();
            return server.sendMsgReply(fd, true, "ok");
        } else if (std.mem.eql(u8, cmd, "latency")) {
            w.formatLatencyStats(app.gpa, &out) catch {};
            return server.sendMsgReply(fd, true, out.items);
        } else if (std.mem.eql(u8, cmd, "save-session")) {
            const sp_ov: ?[]const u8 = if (argv.len > 1) argv[1] else null;
            const saved = w.saveSession(sp_ov) catch return server.sendMsgReply(fd, false, "save failed");
            defer app.gpa.free(saved);
            return server.sendMsgReply(fd, true, saved);
        } else if (std.mem.eql(u8, cmd, "restore-session")) {
            const sp_ov: ?[]const u8 = if (argv.len > 1) argv[1] else null;
            w.restoreSession(sp_ov) catch return server.sendMsgReply(fd, false, "restore failed");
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
            app.syncGlobalModules(&app.base_cfg);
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
            if (std.mem.eql(u8, argv[1], "fractional_scale")) {
                w.applyResize(w.logical_w, w.logical_h);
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
                    if (sp.profile) |pn| {
                        const pr = app.base_cfg.findProfile(pn) orelse {
                            server.sendExit(cfd, 1);
                            continue;
                        };
                        const argv_ov: ?[]const []const u8 = if (sp.argv.len > 0) sp.argv else null;
                        if (app.createWindowWithProfile(pr, argv_ov, if (pr.cwd != null) null else sp.cwd, if (sp.env.len > 0) sp.env else null, cfd, null)) |w| {
                            w.runs_command = sp.argv.len > 0;
                            app.activateFromEnv(w, sp.env);
                        } else |_| server.sendExit(cfd, 1);
                    } else if (app.createWindow(argv, sp.cwd, if (sp.env.len > 0) sp.env else null, cfd, null)) |w| {
                        w.runs_command = sp.argv.len > 0;
                        app.activateFromEnv(w, sp.env);
                    } else |_| server.sendExit(cfd, 1);
                },
                .attach => |at| {
                    if (!server.isValidSessionName(at.name)) {
                        server.sendExit(cfd, 1);
                        continue;
                    }
                    var client_shell_buf: [1][]const u8 = undefined;
                    const argv: []const []const u8 = if (at.argv.len > 0)
                        at.argv
                    else if (!app.base_cfg.shell_explicit) blk: {
                        for (at.env) |kv| {
                            if (std.mem.startsWith(u8, kv, "ZTERM_SHELL=") and kv.len > "ZTERM_SHELL=".len) {
                                client_shell_buf[0] = kv["ZTERM_SHELL=".len..];
                                break :blk client_shell_buf[0..1];
                            }
                        }
                        for (at.env) |kv| {
                            if (std.mem.startsWith(u8, kv, "SHELL=") and kv.len > "SHELL=".len) {
                                client_shell_buf[0] = kv["SHELL=".len..];
                                break :blk client_shell_buf[0..1];
                            }
                        }
                        break :blk app.base_cfg.shell;
                    } else app.base_cfg.shell;
                    if (app.attachOrCreateSession(at.name, argv, at.cwd, if (at.env.len > 0) at.env else null, cfd)) |w| {
                        w.runs_command = at.argv.len > 0;
                        app.activateFromEnv(w, at.env);
                    } else |_| server.sendExit(cfd, 1);
                },
                .msg => |m| app.handleMsg(cfd, m.argv),
            }
        }
    }

    pub fn run(app: *WaylandApp) void {
        const wl_fd = c.wl_display_get_fd(app.display);
        var events: [64]linux.epoll_event = undefined;
        while (app.running) {
            // Reap closed panes in detached sessions
            var di: usize = 0;
            while (di < app.detached_sessions.items.len) {
                var ds = &app.detached_sessions.items[di];
                var pi: usize = 0;
                while (pi < ds.panes.items.len) {
                    const p = ds.panes.items[pi];
                    if (p.pty_closed.load(.acquire)) {
                        _ = ds.workspace.closePane(p.id);
                        _ = ds.panes.swapRemove(pi);
                        _ = p.destroy();
                        continue;
                    }
                    pi += 1;
                }
                if (ds.panes.items.len == 0) {
                    var rem = app.detached_sessions.orderedRemove(di);
                    rem.destroy(app.gpa);
                    continue;
                }
                di += 1;
            }
            // Reap closed panes and detach/destroy windows
            var wi: usize = 0;
            while (wi < app.windows.items.len) {
                const w = app.windows.items[wi];
                var pi: usize = 0;
                while (pi < w.panes.items.len) {
                    const p = w.panes.items[pi];
                    if (p.pty_closed.load(.acquire)) {
                        w.closePane(p, true);
                        continue;
                    }
                    pi += 1;
                }
                if ((w.should_detach or (w.should_close and app.opts.server_mode and w.session_name != null)) and w.panes.items.len > 0) {
                    app.detachWindow(w);
                    continue;
                }
                if (w.should_close or w.panes.items.len == 0) {
                    if (appmod.session.shouldAutosave(w.cfg.save_session, w.runs_command, w.panes.items.len)) {
                        if (w.saveSession(null)) |sp| app.gpa.free(sp) else |_| {}
                    }
                    if (app.focused_win == w) app.focused_win = null;
                    if (app.pointer_win == w) app.pointer_win = null;
                    if (app.dnd_win == w) app.dnd_win = null;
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
                if (fd == app.config_watch.fd) {
                    if (app.config_watch.consumeRelevant() and app.base_cfg.live_reload) {
                        wl_util.setTimerNs(app.reload_timer_fd, 50_000_000, 0);
                    }
                    continue;
                }
                if (fd == app.reload_timer_fd) {
                    wl_util.drainFd(fd);
                    if (app.base_cfg.live_reload) _ = app.reloadConfig();
                    continue;
                }
                if (fd == app.portal_theme.fd and app.portal_theme.active()) {
                    const pr = app.portal_theme.pollRead();
                    if (pr.is_dark) |sd| app.applySystemTheme(sd);
                    if (pr.eof) {
                        wl_util.epollDel(app.epfd, app.portal_theme.fd);
                        app.portal_theme.stop();
                    }
                    continue;
                }
                if (fd == app.repeat_fd) {
                    wl_util.drainFd(fd);
                    if (app.focused_win) |w| if (app.repeat_key) |k| {
                        wl_input.dispatchKey(app, w, k, app.repeat_cp, .repeat);
                    };
                    continue;
                }
                var handled_fd = false;
                for (app.windows.items) |w| {
                    if (fd == w.client_fd and w.session_name != null) {
                        wl_util.epollDel(app.epfd, fd);
                        _ = linux.close(fd);
                        w.client_fd = -1;
                        w.should_detach = true;
                        handled_fd = true;
                        break;
                    }
                    if (fd == w.timer_lower or fd == w.timer_upper) {
                        wl_util.drainFd(fd);
                        w.renderNow();
                        handled_fd = true;
                        break;
                    } else if (fd == w.blink_fd) {
                        wl_util.drainFd(fd);
                        const p = w.activePane();
                        if (w.cfg.blink_timeout_sec > 0 and (wl_util.nowMs() -| w.last_activity_ms) >= @as(u64, w.cfg.blink_timeout_sec) * 1000) {
                            p.lock();
                            p.state.cursor_on = true;
                            p.unlock();
                            w.blink_paused = true;
                            wl_util.disarmTimer(w.blink_fd);
                        } else {
                            p.lock();
                            p.state.cursor_on = !p.state.cursor_on;
                            p.unlock();
                        }
                        w.scheduleRender();
                        handled_fd = true;
                        break;
                    } else {
                        for (w.panes.items) |p| {
                            if (fd == p.wake_fd) {
                                wl_util.drainFd(fd);
                                w.pty_dirty_seen = true;
                                w.scheduleRender();
                                handled_fd = true;
                                break;
                            }
                        }
                        if (handled_fd) break;
                    }
                }
                if (!handled_fd) {
                    for (app.detached_sessions.items) |*ds| {
                        for (ds.panes.items) |p| {
                            if (fd == p.wake_fd) {
                                wl_util.drainFd(fd);
                                handled_fd = true;
                                break;
                            }
                        }
                        if (handled_fd) break;
                    }
                }
            }
        }
    }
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
        if (app.wm_base) |wm| _ = c.xdg_wm_base_add_listener(wm, &wl_window.wm_base_listener, app);
    } else if (std.mem.eql(u8, iface, "wl_seat")) {
        app.seat = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_seat_interface, @min(version, 5)));
        if (app.seat) |s| _ = c.wl_seat_add_listener(s, &wl_input.seat_listener, app);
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
        if (app.bg_effect_mgr) |bm| _ = c.ext_background_effect_manager_v1_add_listener(bm, &wl_window.bg_effect_mgr_listener, app);
    } else if (std.mem.eql(u8, iface, "wp_cursor_shape_manager_v1")) {
        app.cursor_shape_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.wp_cursor_shape_manager_v1_interface, 1));
    } else if (std.mem.eql(u8, iface, "xdg_activation_v1")) {
        app.activation = @ptrCast(c.wl_registry_bind(reg, name, &c.xdg_activation_v1_interface, 1));
    } else if (std.mem.eql(u8, iface, "xdg_toplevel_icon_manager_v1")) {
        app.icon_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.xdg_toplevel_icon_manager_v1_interface, 1));
    }
}

fn onRegistryGlobalRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}

const registry_listener = c.wl_registry_listener{ .global = onRegistryGlobal, .global_remove = onRegistryGlobalRemove };
