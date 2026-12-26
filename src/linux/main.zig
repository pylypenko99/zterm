//! Linux entry point: standalone Wayland terminal, `--server` daemon, or `--client`.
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

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var opts: Options = .{};
    var client_mode = false;
    var cfg_override: ?[]const u8 = null;
    var cmd: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) try cmd.append(arena, args[i]);
            break;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            std.debug.print("zterm {s}\n", .{core.terminal.version});
            return;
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
    const cfg = config.load(cfg_arena.allocator(), sys, cfg_path) catch config.Config{};

    const app = try WaylandApp.init(gpa, cfg, init.environ_map, opts);
    defer app.deinit();

    if (!opts.server_mode) {
        const argv: []const []const u8 = if (cmd.items.len > 0) cmd.items else cfg.shell;
        _ = try app.createWindow(argv, cfg.cwd, null, -1);
    }
    app.run();
}
