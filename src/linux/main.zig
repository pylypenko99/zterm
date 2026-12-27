//! Linux entry point: standalone Wayland terminal, `--server` daemon, `--client`, or `msg` IPC.
const std = @import("std");
const appmod = @import("app");
const config = @import("config");
const core = @import("core");
const server = @import("server.zig");
const Pty = @import("pty.zig").Pty;
const wl_util = @import("wl_util.zig");
const wl_window = @import("wl_window.zig");
const WaylandApp = @import("wayland.zig").WaylandApp;
const Options = @import("wayland.zig").Options;

fn parseSize(s: []const u8) ?struct { usize, usize } {
    const sep = std.mem.findScalar(u8, s, 'x') orelse return null;
    const cols = std.fmt.parseInt(usize, s[0..sep], 10) catch return null;
    const lines = std.fmt.parseInt(usize, s[sep + 1 ..], 10) catch return null;
    return .{ @max(2, cols), @max(1, lines) };
}

fn parseRenderer(s: []const u8) ?config.RendererMode {
    return std.meta.stringToEnum(config.RendererMode, s);
}

const usage_text =
    \\Usage: zterm [OPTIONS] [-- COMMAND...]
    \\       zterm init-config [--force] [--config=PATH]
    \\       zterm settings [--config=PATH]
    \\       zterm theme <list|install FILE [--name=NAME]|remove NAME>
    \\       zterm msg [--socket=PATH] <COMMAND> [ARGS...]
    \\
    \\Options:
    \\  -h, --help                   Show this help message and exit
    \\  -v, --version                Print version and exit
    \\      --config=PATH            Use a specific configuration file
    \\      --config-editor          Open graphical config editor on launch
    \\      --check-config[=PATH]    Validate config and imports, then exit
    \\      --init-config[=PATH]     Generate full documented config file and exit
    \\      --force                  Overwrite existing file with init-config
    \\      --shell=PATH             Override default shell executable
    \\      --opacity=FLOAT          Background opacity (0.0..1.0)
    \\      --opacity-cells          Apply opacity to non-default cell backgrounds
    \\      --blur                   Enable Wayland background blur
    \\      --renderer=MODE          Renderer backend: opengl, shm, gpu, auto, or vulkan (default: opengl)
    \\      --theme=THEME            Initial theme: dark, light, or auto
    \\  -d, --working-directory=DIR  Initial working directory
    \\  -W, --window-size-chars=CxL  Initial window size (e.g. 100x30)
    \\      --history=N              Scrollback history line count
    \\      --latency-log            Log key-to-screen latency samples to stderr
    \\      --restore-session[=PATH] Restore tabs/splits/cwds from session file
    \\      --session=PATH           Override session file path
    \\      --server[=SOCKET]        Run as background daemon
    \\      --client[=SOCKET]        Open a new window via running server
    \\      --attach=NAME            Attach to (or create) named persistent session
    \\      --session-name=NAME      Alias for --attach=NAME
    \\      --profile=NAME           Launch using named [profiles.NAME]
    \\      --list-profiles          List configured profiles and exit
    \\  -e, --                       Execute remaining arguments as command
    \\
;

fn printInitConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, sys: config.System, target: ?[]const u8, force: bool) noreturn {
    const path = config.writeDefaultConfig(arena, sys, target, force) catch |err| {
        const msg = switch (err) {
            error.AlreadyExists => std.fmt.allocPrint(
                gpa,
                "zterm: config already exists: {s} (use --force to overwrite)\n",
                .{target orelse (config.userConfigPath(arena, sys) catch "~/.config/zterm/zterm.toml")},
            ) catch "zterm: config already exists (use --force to overwrite)\n",
            else => std.fmt.allocPrint(gpa, "zterm: failed to write config: {t}\n", .{err}) catch "zterm: failed to write config\n",
        };
        server.writeAll(2, msg) catch {};
        std.process.exit(1);
    };
    const msg = std.fmt.allocPrint(gpa, "Created config: {s}\n", .{path}) catch "Created config\n";
    server.writeAll(1, msg) catch {};
    std.process.exit(0);
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const sys: config.System = .{ .io = init.io, .env = init.environ_map };

    if (args.len >= 2 and std.mem.eql(u8, args[1], "init-config")) {
        var target: ?[]const u8 = null;
        var force = false;
        var j: usize = 2;
        while (j < args.len) : (j += 1) {
            const a = args[j];
            if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
                server.writeAll(1, usage_text) catch {};
                return;
            } else if (std.mem.eql(u8, a, "--force") or std.mem.eql(u8, a, "-f")) {
                force = true;
            } else if (std.mem.startsWith(u8, a, "--config=")) {
                target = a["--config=".len..];
            } else if (std.mem.eql(u8, a, "--config") and j + 1 < args.len) {
                j += 1;
                target = args[j];
            } else {
                const msg = std.fmt.allocPrint(gpa, "zterm init-config: unknown option: {s}\n", .{a}) catch "zterm init-config: unknown option\n";
                server.writeAll(2, msg) catch {};
                std.process.exit(1);
            }
        }
        printInitConfig(gpa, arena, sys, target, force);
    }

    if (args.len >= 2 and std.mem.eql(u8, args[1], "theme")) {
        if (args.len < 3 or std.mem.eql(u8, args[2], "list")) {
            const list = try config.themes.listThemes(arena, sys);
            for (list) |t| {
                const line = std.fmt.allocPrint(gpa, "{s}\t{s}\t{s}\n", .{
                    t.name,
                    if (t.is_dark) "dark" else "light",
                    if (t.builtin) "builtin" else "user",
                }) catch continue;
                defer gpa.free(line);
                server.writeAll(1, line) catch {};
            }
            return;
        }
        const sub = args[2];
        if (std.mem.eql(u8, sub, "install")) {
            if (args.len < 4) {
                server.writeAll(2, "zterm theme install: missing file path\n") catch {};
                std.process.exit(1);
            }
            const src_path = args[3];
            var name_ov: ?[]const u8 = null;
            var j: usize = 4;
            while (j < args.len) : (j += 1) {
                if (std.mem.startsWith(u8, args[j], "--name=")) {
                    name_ov = args[j]["--name=".len..];
                } else if (std.mem.eql(u8, args[j], "--name") and j + 1 < args.len) {
                    j += 1;
                    name_ov = args[j];
                } else {
                    const msg = std.fmt.allocPrint(gpa, "zterm theme install: unknown option: {s}\n", .{args[j]}) catch "zterm theme install: unknown option\n";
                    server.writeAll(2, msg) catch {};
                    std.process.exit(1);
                }
            }
            var rep: config.validate.Report = .{};
            defer rep.deinit(gpa);
            const dst = config.themes.installTheme(gpa, arena, sys, src_path, name_ov, &rep) catch |err| {
                if (!rep.ok()) {
                    const body = try rep.formatAlloc(gpa);
                    defer gpa.free(body);
                    server.writeAll(2, body) catch {};
                } else {
                    const msg = std.fmt.allocPrint(gpa, "zterm theme install: {t}\n", .{err}) catch "zterm theme install failed\n";
                    server.writeAll(2, msg) catch {};
                }
                std.process.exit(1);
            };
            const msg = std.fmt.allocPrint(gpa, "Installed theme: {s}\n", .{dst}) catch "Installed theme\n";
            server.writeAll(1, msg) catch {};
            return;
        }
        if (std.mem.eql(u8, sub, "remove")) {
            if (args.len < 4) {
                server.writeAll(2, "zterm theme remove: missing theme name\n") catch {};
                std.process.exit(1);
            }
            const dst = config.themes.removeTheme(arena, sys, args[3]) catch |err| {
                const msg = std.fmt.allocPrint(gpa, "zterm theme remove: {t}\n", .{err}) catch "zterm theme remove failed\n";
                server.writeAll(2, msg) catch {};
                std.process.exit(1);
            };
            const msg = std.fmt.allocPrint(gpa, "Removed theme: {s}\n", .{dst}) catch "Removed theme\n";
            server.writeAll(1, msg) catch {};
            return;
        }
        const msg = std.fmt.allocPrint(gpa, "zterm theme: unknown subcommand: {s}\n", .{sub}) catch "zterm theme: unknown subcommand\n";
        server.writeAll(2, msg) catch {};
        std.process.exit(1);
    }

    if (args.len >= 2 and std.mem.eql(u8, args[1], "settings")) {
        var cfg_override_s: ?[]const u8 = null;
        var j: usize = 2;
        while (j < args.len) : (j += 1) {
            if (std.mem.eql(u8, args[j], "-h") or std.mem.eql(u8, args[j], "--help")) {
                server.writeAll(1, usage_text) catch {};
                return;
            } else if (std.mem.startsWith(u8, args[j], "--config=")) {
                cfg_override_s = args[j]["--config=".len..];
            } else if (std.mem.eql(u8, args[j], "--config") and j + 1 < args.len) {
                j += 1;
                cfg_override_s = args[j];
            } else {
                const msg = std.fmt.allocPrint(gpa, "zterm settings: unknown option: {s}\n", .{args[j]}) catch "zterm settings: unknown option\n";
                server.writeAll(2, msg) catch {};
                std.process.exit(1);
            }
        }
        var s_opts: Options = .{ .open_config_editor = true };
        s_opts.log_render_timer = if (init.environ_map.get("ZTERM_RENDER_TIMER")) |v| std.mem.eql(u8, v, "1") else false;
        var s_arena = std.heap.ArenaAllocator.init(gpa);
        defer s_arena.deinit();
        const s_path = cfg_override_s orelse try config.ensureDefaultPath(gpa, sys);
        defer if (cfg_override_s == null) gpa.free(s_path);
        const s_loaded = config.loadOrDefaultWithImports(s_arena.allocator(), sys, s_path);
        const s_app = try WaylandApp.init(gpa, s_loaded.cfg, s_path, s_loaded.imports, init.io, init.environ_map, s_opts);
        defer s_app.deinit();
        const s_win = try s_app.createWindow(s_loaded.cfg.shell, s_loaded.cfg.cwd, null, -1, null);
        s_win.openConfigEditor();
        s_app.run();
        return;
    }

    if (args.len >= 2 and std.mem.eql(u8, args[1], "msg")) {
        var sock: ?[]const u8 = null;
        var rest: std.ArrayList([]const u8) = .empty;
        var j: usize = 2;
        while (j < args.len) : (j += 1) {
            if (std.mem.startsWith(u8, args[j], "--socket=")) {
                sock = args[j]["--socket=".len..];
            } else {
                try rest.append(arena, args[j]);
            }
        }
        const sp = sock orelse init.environ_map.get("ZTERM_LISTEN_SOCKET") orelse try server.defaultSocketPath(gpa, init.environ_map);
        defer if (sock == null and init.environ_map.get("ZTERM_LISTEN_SOCKET") == null) gpa.free(sp);
        const rep = try server.runMsg(gpa, sp, rest.items);
        defer gpa.free(rep.body);
        if (rep.body.len > 0) {
            const fd: std.os.linux.fd_t = if (rep.ok) 1 else 2;
            server.writeAll(fd, rep.body) catch {};
            if (rep.body[rep.body.len - 1] != '\n') server.writeAll(fd, "\n") catch {};
        }
        std.process.exit(if (rep.ok) 0 else 1);
    }

    var opts: Options = .{};
    var client_mode = false;
    var attach_name: ?[]const u8 = null;
    var profile_name: ?[]const u8 = null;
    var list_profiles_mode = false;
    var check_config_mode = false;
    var check_config_target: ?[]const u8 = null;
    var init_config_mode = false;
    var init_config_target: ?[]const u8 = null;
    var force_flag = false;
    var cfg_override: ?[]const u8 = null;
    var shell_override: ?[]const u8 = null;
    var wd_override: ?[]const u8 = null;
    var opacity_cells_override: ?bool = null;
    var cmd: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--") or std.mem.eql(u8, a, "-e")) {
            i += 1;
            while (i < args.len) : (i += 1) try cmd.append(arena, args[i]);
            break;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            server.writeAll(1, usage_text) catch {};
            return;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            const ver_msg = "zterm " ++ core.terminal.version ++ "\n";
            server.writeAll(1, ver_msg) catch {};
            return;
        } else if (std.mem.eql(u8, a, "--check-config")) {
            check_config_mode = true;
        } else if (std.mem.eql(u8, a, "--config-editor")) {
            opts.open_config_editor = true;
        } else if (std.mem.startsWith(u8, a, "--check-config=")) {
            check_config_mode = true;
            check_config_target = a["--check-config=".len..];
        } else if (std.mem.eql(u8, a, "--init-config")) {
            init_config_mode = true;
        } else if (std.mem.startsWith(u8, a, "--init-config=")) {
            init_config_mode = true;
            init_config_target = a["--init-config=".len..];
        } else if (std.mem.eql(u8, a, "--force")) {
            force_flag = true;
        } else if (std.mem.startsWith(u8, a, "--shell=")) {
            shell_override = a["--shell=".len..];
        } else if (std.mem.eql(u8, a, "--shell")) {
            if (i + 1 < args.len) {
                i += 1;
                shell_override = args[i];
            }
        } else if (std.mem.eql(u8, a, "--opacity-cells")) {
            opacity_cells_override = true;
        } else if (std.mem.eql(u8, a, "--server")) {
            opts.server_mode = true;
        } else if (std.mem.startsWith(u8, a, "--server=")) {
            opts.server_mode = true;
            opts.socket_path = a["--server=".len..];
        } else if (std.mem.eql(u8, a, "--client")) {
            client_mode = true;
        } else if (std.mem.startsWith(u8, a, "--client=")) {
            client_mode = true;
            opts.socket_path = a["--client=".len..];
        } else if (std.mem.startsWith(u8, a, "--attach=")) {
            attach_name = a["--attach=".len..];
        } else if (std.mem.eql(u8, a, "--attach") and i + 1 < args.len) {
            i += 1;
            attach_name = args[i];
        } else if (std.mem.startsWith(u8, a, "--session-name=")) {
            attach_name = a["--session-name=".len..];
        } else if (std.mem.eql(u8, a, "--session-name") and i + 1 < args.len) {
            i += 1;
            attach_name = args[i];
        } else if (std.mem.startsWith(u8, a, "--profile=")) {
            profile_name = a["--profile=".len..];
        } else if (std.mem.eql(u8, a, "--profile") and i + 1 < args.len) {
            i += 1;
            profile_name = args[i];
        } else if (std.mem.eql(u8, a, "--list-profiles")) {
            list_profiles_mode = true;
        } else if (std.mem.eql(u8, a, "-W") or std.mem.eql(u8, a, "--window-size-chars")) {
            if (i + 1 < args.len) {
                i += 1;
                if (parseSize(args[i])) |sz| {
                    opts.cols = sz[0];
                    opts.lines = sz[1];
                }
            }
        } else if (std.mem.startsWith(u8, a, "--window-size-chars=")) {
            if (parseSize(a["--window-size-chars=".len..])) |sz| {
                opts.cols = sz[0];
                opts.lines = sz[1];
            }
        } else if (std.mem.startsWith(u8, a, "--history=")) {
            opts.history = std.fmt.parseInt(usize, a["--history=".len..], 10) catch null;
        } else if (std.mem.eql(u8, a, "--latency-log")) {
            opts.log_latency = true;
        } else if (std.mem.eql(u8, a, "--restore-session")) {
            opts.restore_session = true;
        } else if (std.mem.startsWith(u8, a, "--restore-session=")) {
            opts.restore_session = true;
            opts.session_path = a["--restore-session=".len..];
        } else if (std.mem.startsWith(u8, a, "--session=")) {
            opts.session_path = a["--session=".len..];
        } else if (std.mem.startsWith(u8, a, "--renderer=")) {
            opts.renderer = parseRenderer(a["--renderer=".len..]);
        } else if (std.mem.startsWith(u8, a, "--opacity=")) {
            const v = std.fmt.parseFloat(f32, a["--opacity=".len..]) catch null;
            if (v) |f| opts.opacity = std.math.clamp(f, 0.0, 1.0);
        } else if (std.mem.eql(u8, a, "--blur")) {
            opts.blur = true;
        } else if (std.mem.startsWith(u8, a, "--theme=")) {
            const th = a["--theme=".len..];
            if (std.mem.eql(u8, th, "light")) opts.theme = .light else if (std.mem.eql(u8, th, "dark")) opts.theme = .dark else if (std.mem.eql(u8, th, "auto")) opts.theme = .auto;
        } else if (std.mem.startsWith(u8, a, "--working-directory=")) {
            wd_override = a["--working-directory=".len..];
        } else if ((std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "--working-directory")) and i + 1 < args.len) {
            i += 1;
            wd_override = args[i];
        } else if (std.mem.startsWith(u8, a, "--config=")) {
            cfg_override = a["--config=".len..];
        } else if (std.mem.eql(u8, a, "--config") and i + 1 < args.len) {
            i += 1;
            cfg_override = args[i];
        } else if (a.len > 1 and a[0] == '-') {
            const msg = std.fmt.allocPrint(gpa, "zterm: unknown option: {s}\n", .{a}) catch "zterm: unknown option\n";
            server.writeAll(2, msg) catch {};
            std.process.exit(1);
        } else {
            try cmd.append(arena, a);
            while (i + 1 < args.len) {
                i += 1;
                try cmd.append(arena, args[i]);
            }
            break;
        }
    }

    if (check_config_mode) {
        const target = check_config_target orelse cfg_override orelse try config.defaultPath(arena, sys);
        var rep = try config.checkConfig(gpa, sys, target);
        defer rep.deinit(gpa);
        if (rep.ok()) {
            const msg = std.fmt.allocPrint(gpa, "Config OK: {s}\n", .{target}) catch "Config OK\n";
            server.writeAll(1, msg) catch {};
            std.process.exit(0);
        }
        const body = try rep.formatAlloc(gpa);
        defer gpa.free(body);
        server.writeAll(2, body) catch {};
        std.process.exit(1);
    }

    if (list_profiles_mode) {
        const cfg_path = cfg_override orelse try config.defaultPath(gpa, sys);
        defer if (cfg_override == null) gpa.free(cfg_path);
        const loaded = config.loadOrDefaultWithImports(arena, sys, cfg_path);
        for (loaded.cfg.profiles) |pr| {
            const line = std.fmt.allocPrint(gpa, "{s}\t{s}\t{s}\n", .{
                pr.name,
                pr.title orelse "",
                pr.cwd orelse "",
            }) catch continue;
            defer gpa.free(line);
            server.writeAll(1, line) catch {};
        }
        return;
    }

    if (init_config_mode) {
        printInitConfig(gpa, arena, sys, init_config_target orelse cfg_override, force_flag);
    }

    if (attach_name != null and !opts.server_mode) {
        client_mode = true;
    }

    if (client_mode) {
        const sp = opts.socket_path orelse try server.defaultSocketPath(gpa, init.environ_map);
        defer if (opts.socket_path == null) gpa.free(sp);
        if (attach_name) |sname| {
            if (!server.isValidSessionName(sname)) {
                const msg = std.fmt.allocPrint(gpa, "zterm: invalid session name: {s}\n", .{sname}) catch "zterm: invalid session name\n";
                server.writeAll(2, msg) catch {};
                std.process.exit(1);
            }
            const code = try server.runAttachClientWithCwd(gpa, sp, sname, wd_override, cmd.items, init.environ_map);
            std.process.exit(code);
        }
        const code = try server.runClientWithOptions(gpa, sp, profile_name, wd_override, cmd.items, init.environ_map);
        std.process.exit(code);
    }

    opts.log_render_timer = if (init.environ_map.get("ZTERM_RENDER_TIMER")) |v| std.mem.eql(u8, v, "1") else false;
    opts.startup_log = init.environ_map.get("ZTERM_STARTUP_LOG");
    if (!opts.log_latency) {
        opts.log_latency = if (init.environ_map.get("ZTERM_LATENCY_LOG")) |v| std.mem.eql(u8, v, "1") else false;
    }

    var cfg_arena = std.heap.ArenaAllocator.init(gpa);
    defer cfg_arena.deinit();
    const cfg_path = cfg_override orelse try config.ensureDefaultPath(gpa, sys);
    defer if (cfg_override == null) gpa.free(cfg_path);
    const loaded = config.loadOrDefaultWithImports(cfg_arena.allocator(), sys, cfg_path);
    var cfg = loaded.cfg;
    if (shell_override) |sh| {
        const sh_slice = try cfg_arena.allocator().alloc([]const u8, 1);
        sh_slice[0] = sh;
        cfg.shell = sh_slice;
        cfg.shell_explicit = true;
    }
    if (opts.renderer) |r| {
        cfg.renderer = r;
        cfg.modules.renderer.backend = r;
    }
    if (opts.opacity) |o| {
        cfg.opacity = o;
        cfg.modules.appearance.enabled = true;
        cfg.modules.appearance.opacity = o;
    }
    if (opacity_cells_override) |oc| {
        cfg.opacity_cells = oc;
        cfg.modules.appearance.opacity_cells = oc;
    }
    if (opts.blur) {
        cfg.blur = true;
        cfg.modules.appearance.enabled = true;
        cfg.modules.appearance.blur = true;
    }
    if (opts.theme) |t| {
        cfg.theme = t;
        cfg.modules.theme.mode = t;
    }
    if (wd_override) |wd| {
        cfg.cwd = wd;
    }

    const has_command = cmd.items.len > 0;
    const selected_prof: ?*const config.Profile = if (!opts.server_mode) blk: {
        if (profile_name) |pn| {
            break :blk cfg.findProfile(pn) orelse {
                const msg = std.fmt.allocPrint(gpa, "zterm: unknown profile: {s}\n", .{pn}) catch "zterm: unknown profile\n";
                server.writeAll(2, msg) catch {};
                std.process.exit(1);
            };
        }
        break :blk null;
    } else null;

    var pre_server_fd: std.os.linux.fd_t = -1;
    var pre_socket_path: ?[]u8 = null;
    var pre_pty: ?Pty = null;
    var early_spawn_ns: u64 = 0;
    const should_restore = appmod.session.shouldRestore(opts.restore_session, cfg.save_session, has_command);
    if (!opts.server_mode) {
        if (cfg.modules.ipc.enabled and cfg.modules.ipc.standalone_socket) {
            const sp = if (opts.socket_path) |s|
                try gpa.dupe(u8, s)
            else
                try server.defaultPidSocketPath(gpa, init.environ_map);
            if (server.listen(sp)) |sfd| {
                pre_server_fd = sfd;
                pre_socket_path = sp;
                opts.pre_server_fd = sfd;
                opts.pre_socket_path = sp;
            } else |_| {
                gpa.free(sp);
            }
        }
        const has_wl = init.environ_map.get("WAYLAND_DISPLAY") != null or init.environ_map.get("WAYLAND_SOCKET") != null;
        if (has_wl and !should_restore) {
            const argv = if (has_command) cmd.items else if (selected_prof) |pr| (pr.shell orelse cfg.shell) else cfg.shell;
            const cwd = wd_override orelse if (selected_prof) |pr| (pr.cwd orelse cfg.cwd) else cfg.cwd;
            const prof_env: []const [2][]const u8 = if (selected_prof) |pr| pr.env else &.{};
            early_spawn_ns = wl_util.nowNs();
            pre_pty = wl_window.Window.spawnStandalonePty(
                gpa,
                init.environ_map,
                pre_socket_path,
                cfg.env,
                prof_env,
                cfg.term,
                cfg.modules.shell_integration.enabled and cfg.modules.shell_integration.auto_inject,
                argv,
                cwd,
                opts.cols orelse cfg.cols,
                opts.lines orelse cfg.lines,
            ) catch null;
        }
    }
    errdefer {
        if (pre_pty) |*p| _ = p.close();
        if (pre_server_fd >= 0) _ = std.os.linux.close(pre_server_fd);
        if (pre_socket_path) |sp| {
            if (gpa.dupeSentinel(u8, sp, 0) catch null) |spz| {
                defer gpa.free(spz);
                _ = std.os.linux.unlink(spz.ptr);
            }
            gpa.free(sp);
        }
    }

    const app = try WaylandApp.init(gpa, cfg, cfg_path, loaded.imports, init.io, init.environ_map, opts);
    pre_server_fd = -1;
    pre_socket_path = null;
    defer app.deinit();

    if (!opts.server_mode) {
        const pty_to_take = pre_pty;
        pre_pty = null;
        const win = if (selected_prof) |pr|
            try app.createWindowWithProfileAndPrePty(pr, if (has_command) cmd.items else null, wd_override, pty_to_take, early_spawn_ns)
        else
            try app.createWindowWithPrePty(if (has_command) cmd.items else cfg.shell, cfg.cwd, pty_to_take, early_spawn_ns);
        win.runs_command = has_command;
        if (opts.restore_session and has_command) {
            std.debug.print("zterm: --restore-session is ignored when a command is given\n", .{});
        }
        if (should_restore) {
            win.restoreSession(opts.session_path) catch {};
        }
        if (opts.open_config_editor) win.openConfigEditor();
    }
    app.run();
}
