//! Zero-dependency lightweight client for `zterm --server` and `zterm msg`.
//! Links no libc, Wayland, EGL, FreeType, fontconfig, or HarfBuzz.
const std = @import("std");
const core = @import("core");
const server = @import("server.zig");

const usage_text =
    \\Usage: zterm-client [OPTIONS] [-- COMMAND...]
    \\       zterm-client msg [--socket=PATH] <COMMAND> [ARGS...]
    \\
    \\Options:
    \\  -h, --help                 Show this help message and exit
    \\  -v, --version              Print version and exit
    \\  -s, --socket=PATH          Server Unix socket path
    \\      --server-socket=PATH   Alias for --socket=PATH
    \\      --profile=NAME         Launch using named [profiles.NAME]
    \\      --attach=NAME          Attach to (or create) named persistent session
    \\      --session-name=NAME    Alias for --attach=NAME
    \\  -d, --working-directory=D  Initial working directory
    \\  -e, --                     Execute remaining arguments as command
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len >= 2 and std.mem.eql(u8, args[1], "msg")) {
        var sock: ?[]const u8 = null;
        var rest: std.ArrayList([]const u8) = .empty;
        var j: usize = 2;
        while (j < args.len) : (j += 1) {
            const a = args[j];
            if (std.mem.startsWith(u8, a, "--socket=")) {
                sock = a["--socket=".len..];
            } else if ((std.mem.eql(u8, a, "--socket") or std.mem.eql(u8, a, "-s")) and j + 1 < args.len) {
                j += 1;
                sock = args[j];
            } else if (std.mem.startsWith(u8, a, "--server-socket=")) {
                sock = a["--server-socket=".len..];
            } else {
                try rest.append(arena, a);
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

    var sock: ?[]const u8 = null;
    var profile_name: ?[]const u8 = null;
    var attach_name: ?[]const u8 = null;
    var wd_override: ?[]const u8 = null;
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
            server.writeAll(1, "zterm-client " ++ core.terminal.version ++ "\n") catch {};
            return;
        } else if (std.mem.startsWith(u8, a, "--socket=")) {
            sock = a["--socket=".len..];
        } else if (std.mem.startsWith(u8, a, "--server-socket=")) {
            sock = a["--server-socket=".len..];
        } else if ((std.mem.eql(u8, a, "-s") or std.mem.eql(u8, a, "--socket") or std.mem.eql(u8, a, "--server-socket")) and i + 1 < args.len) {
            i += 1;
            sock = args[i];
        } else if (std.mem.startsWith(u8, a, "--profile=")) {
            profile_name = a["--profile=".len..];
        } else if (std.mem.eql(u8, a, "--profile") and i + 1 < args.len) {
            i += 1;
            profile_name = args[i];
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
        } else if (std.mem.startsWith(u8, a, "--working-directory=")) {
            wd_override = a["--working-directory=".len..];
        } else if ((std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "--working-directory")) and i + 1 < args.len) {
            i += 1;
            wd_override = args[i];
        } else if (a.len > 1 and a[0] == '-') {
            const msg = std.fmt.allocPrint(gpa, "zterm-client: unknown option: {s}\n", .{a}) catch "zterm-client: unknown option\n";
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

    const sp = sock orelse try server.defaultSocketPath(gpa, init.environ_map);
    defer if (sock == null) gpa.free(sp);
    if (attach_name) |sname| {
        if (!server.isValidSessionName(sname)) {
            const msg = std.fmt.allocPrint(gpa, "zterm-client: invalid session name: {s}\n", .{sname}) catch "zterm-client: invalid session name\n";
            server.writeAll(2, msg) catch {};
            std.process.exit(1);
        }
        const code = try server.runAttachClientWithCwd(gpa, sp, sname, wd_override, cmd.items, init.environ_map);
        std.process.exit(code);
    }
    const code = try server.runClientWithOptions(gpa, sp, profile_name, wd_override, cmd.items, init.environ_map);
    std.process.exit(code);
}
