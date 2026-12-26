//! Linux entry point: standalone Wayland terminal, `--server` daemon, `--client`, or `msg` IPC.
const std = @import("std");
const config = @import("config");
const core = @import("core");
const server = @import("server.zig");
const WaylandApp = @import("wayland.zig").WaylandApp;
const Options = @import("wayland.zig").Options;

fn parseSize(s: []const u8) ?struct { usize, usize } {
    const sep = std.mem.findScalar(u8, s, 'x') orelse return null;
    const cols = std.fmt.parseInt(usize, s[0..sep], 10) catch return null;
    const lines = std.fmt.parseInt(usize, s[sep + 1 ..], 10) catch return null;
    return .{ @max(2, cols), @max(1, lines) };
}

fn parseRenderer(s: []const u8) ?config.RendererMode {
    if (std.mem.eql(u8, s, "shm")) return .shm;
    if (std.mem.eql(u8, s, "gpu")) return .gpu;
    if (std.mem.eql(u8, s, "auto")) return .auto;
    return null;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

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
    var cfg_override: ?[]const u8 = null;
    var shell_override: ?[]const u8 = null;
    var opacity_cells_override: ?bool = null;
    var cmd: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--") or std.mem.eql(u8, a, "-e")) {
            i += 1;
            while (i < args.len) : (i += 1) try cmd.append(arena, args[i]);
            break;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            std.debug.print("zterm {s}\n", .{core.terminal.version});
            return;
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
        } else if (std.mem.startsWith(u8, a, "--renderer=")) {
            opts.renderer = parseRenderer(a["--renderer=".len..]);
        } else if (std.mem.startsWith(u8, a, "--opacity=")) {
            const v = std.fmt.parseFloat(f32, a["--opacity=".len..]) catch null;
            if (v) |f| opts.opacity = std.math.clamp(f, 0.0, 1.0);
        } else if (std.mem.eql(u8, a, "--blur")) {
            opts.blur = true;
        } else if (std.mem.startsWith(u8, a, "--theme=")) {
            const th = a["--theme=".len..];
            if (std.mem.eql(u8, th, "light")) opts.theme = .light else if (std.mem.eql(u8, th, "dark")) opts.theme = .dark;
        } else if (std.mem.startsWith(u8, a, "--config=")) {
            cfg_override = a["--config=".len..];
        } else {
            try cmd.append(arena, a);
            while (i + 1 < args.len) {
                i += 1;
                try cmd.append(arena, args[i]);
            }
            break;
        }
    }

    if (client_mode) {
        const sp = opts.socket_path orelse try server.defaultSocketPath(gpa, init.environ_map);
        defer if (opts.socket_path == null) gpa.free(sp);
        const code = try server.runClient(gpa, sp, cmd.items, init.environ_map);
        std.process.exit(code);
    }

    opts.log_render_timer = if (init.environ_map.get("ZTERM_RENDER_TIMER")) |v| std.mem.eql(u8, v, "1") else false;

    var cfg_arena = std.heap.ArenaAllocator.init(gpa);
    defer cfg_arena.deinit();
    const sys: config.System = .{ .io = init.io, .env = init.environ_map };
    const cfg_path = cfg_override orelse try config.defaultPath(gpa, sys);
    defer if (cfg_override == null) gpa.free(cfg_path);
    var cfg = config.loadOrDefault(cfg_arena.allocator(), sys, cfg_path);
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

    const app = try WaylandApp.init(gpa, cfg, cfg_path, init.io, init.environ_map, opts);
    defer app.deinit();

    if (!opts.server_mode) {
        const argv: []const []const u8 = if (cmd.items.len > 0) cmd.items else cfg.shell;
        _ = try app.createWindow(argv, cfg.cwd, null, -1);
    }
    app.run();
}
