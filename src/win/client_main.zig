//! Lightweight console client for `zterm --server` and `zterm msg` on Windows.
//! Links only standard Win32 kernel32 (no GUI, DirectWrite, OpenGL, or Vulkan).
const std = @import("std");
const c = @import("c");
const core = @import("core");
const server = @import("server.zig");

const usage_text =
    \\Usage: zterm-client [OPTIONS] [-- COMMAND...]
    \\       zterm-client msg [--socket=PIPE] <COMMAND> [ARGS...]
    \\
    \\Options:
    \\  -h, --help                 Show this help message and exit
    \\  -v, --version              Print version and exit
    \\  -s, --socket=PIPE          Server Named Pipe name or path
    \\      --server-socket=PIPE   Alias for --socket=PIPE
    \\      --profile=NAME         Launch using named [profiles.NAME]
    \\      --attach=NAME          Attach to (or create) named persistent session
    \\      --session-name=NAME    Alias for --attach=NAME
    \\  -d, --working-directory=D  Initial working directory
    \\  -e, --                     Execute remaining arguments as command
    \\
;

fn writeStd(is_err: bool, bytes: []const u8) void {
    if (bytes.len == 0) return;
    const h = c.GetStdHandle(if (is_err) c.STD_ERROR_HANDLE else c.STD_OUTPUT_HANDLE);
    if (h == null or h == c.INVALID_HANDLE_VALUE) return;
    var rest = bytes;
    while (rest.len > 0) {
        var n: c.DWORD = 0;
        const chunk: c.DWORD = @intCast(@min(rest.len, 65536));
        if (c.WriteFile(h, rest.ptr, chunk, &n, null) == 0 or n == 0) break;
        rest = rest[n..];
    }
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
        const env_sock = init.environ_map.get("ZTERM_LISTEN_SOCKET");
        const sp = sock orelse env_sock orelse try server.defaultPipeName(gpa, init.environ_map);
        defer if (sock == null and env_sock == null) gpa.free(sp);
        const rep = server.runMsg(gpa, sp, rest.items) catch |err| {
            const msg = std.fmt.allocPrint(gpa, "zterm-client: msg failed ({t}): {s}\n", .{ err, sp }) catch "zterm-client: msg failed\n";
            defer gpa.free(msg);
            writeStd(true, msg);
            c.ExitProcess(1);
        };
        defer gpa.free(rep.body);
        if (rep.body.len > 0) {
            writeStd(!rep.ok, rep.body);
            if (rep.body[rep.body.len - 1] != '\n') writeStd(!rep.ok, "\n");
        }
        c.ExitProcess(if (rep.ok) 0 else 1);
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
            writeStd(false, usage_text);
            c.ExitProcess(0);
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            writeStd(false, "zterm-client " ++ core.terminal.version ++ "\n");
            c.ExitProcess(0);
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
            writeStd(true, msg);
            c.ExitProcess(1);
        } else {
            try cmd.append(arena, a);
            while (i + 1 < args.len) {
                i += 1;
                try cmd.append(arena, args[i]);
            }
            break;
        }
    }

    const sp = sock orelse try server.defaultPipeName(gpa, init.environ_map);
    defer if (sock == null) gpa.free(sp);
    if (attach_name) |sname| {
        if (!server.isValidSessionName(sname)) {
            const msg = std.fmt.allocPrint(gpa, "zterm-client: invalid session name: {s}\n", .{sname}) catch "zterm-client: invalid session name\n";
            writeStd(true, msg);
            c.ExitProcess(1);
        }
        const code = server.runAttachClientWithCwd(gpa, sp, sname, wd_override, cmd.items, init.environ_map) catch |err| {
            const msg = std.fmt.allocPrint(gpa, "zterm-client: attach failed ({t}): {s}\n", .{ err, sp }) catch "zterm-client: attach failed\n";
            writeStd(true, msg);
            c.ExitProcess(1);
        };
        c.ExitProcess(code);
    }
    const code = server.runClientWithOptions(gpa, sp, profile_name, wd_override, cmd.items, init.environ_map) catch |err| {
        const msg = std.fmt.allocPrint(gpa, "zterm-client: connect failed ({t}): {s}\n", .{ err, sp }) catch "zterm-client: connect failed\n";
        writeStd(true, msg);
        c.ExitProcess(1);
    };
    c.ExitProcess(code);
}
