//! Linux pseudoterminal session, using system calls directly. Same interface as win/pty.zig.
const std = @import("std");
const linux = std.os.linux;

pub const Pty = struct {
    gpa: std.mem.Allocator,
    fd: linux.fd_t,
    pid: linux.pid_t,

    const WinSize = extern struct { row: u16, col: u16, x: u16 = 0, y: u16 = 0 };

    fn check(rc: usize) !usize {
        return if (linux.errno(rc) == .SUCCESS) rc else error.System;
    }

    fn winSize(cols: usize, lines: usize) WinSize {
        return .{ .row = @intCast(@min(lines, 65535)), .col = @intCast(@min(cols, 65535)) };
    }

    pub fn spawn(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, argv: []const []const u8, cwd: ?[]const u8, cols: usize, lines: usize) !Pty {
        return spawnWithEnv(gpa, env, &.{}, argv, cwd, cols, lines);
    }

    pub fn spawnRawEnv(gpa: std.mem.Allocator, env_pairs: []const []const u8, argv: []const []const u8, cwd: ?[]const u8, cols: usize, lines: usize) !Pty {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const args = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (args, argv) |*a, s| a.* = (try arena.dupeSentinel(u8, s, 0)).ptr;
        const vars = try arena.allocSentinel(?[*:0]const u8, env_pairs.len, null);
        for (vars, env_pairs) |*v, kv| v.* = (try arena.dupeSentinel(u8, kv, 0)).ptr;

        var path_val: []const u8 = "/usr/bin:/bin";
        for (env_pairs) |kv| {
            if (std.mem.startsWith(u8, kv, "PATH=")) path_val = kv[5..];
        }
        return spawnPrepared(gpa, arena, args, vars, path_val, argv[0], cwd, cols, lines);
    }

    pub fn spawnWithEnv(
        gpa: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        extra_env: []const [2][]const u8,
        argv: []const []const u8,
        cwd: ?[]const u8,
        cols: usize,
        lines: usize,
    ) !Pty {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const args = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (args, argv) |*a, s| a.* = (try arena.dupeSentinel(u8, s, 0)).ptr;

        var merged: std.ArrayList([]const u8) = .empty;
        for (env.keys(), env.values()) |k, x| {
            var overridden = false;
            for (extra_env) |e| if (std.mem.eql(u8, k, e[0])) {
                overridden = true;
                break;
            };
            if (overridden) continue;
            try merged.append(arena, try std.mem.concat(arena, u8, &.{ k, "=", x }));
        }
        for (extra_env) |e| {
            try merged.append(arena, try std.mem.concat(arena, u8, &.{ e[0], "=", e[1] }));
        }
        const vars = try arena.allocSentinel(?[*:0]const u8, merged.items.len, null);
        for (vars, merged.items) |*v, kv| v.* = (try arena.dupeSentinel(u8, kv, 0)).ptr;
        return spawnPrepared(gpa, arena, args, vars, env.get("PATH") orelse "/usr/bin:/bin", argv[0], cwd, cols, lines);
    }

    fn spawnPrepared(
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        args: [:null]?[*:0]const u8,
        vars: [:null]?[*:0]const u8,
        path_val: []const u8,
        prog: []const u8,
        cwd: ?[]const u8,
        cols: usize,
        lines: usize,
    ) !Pty {
        var paths: std.ArrayList([*:0]const u8) = .empty;
        if (std.mem.findScalar(u8, prog, '/') != null) {
            try paths.append(arena, args[0].?);
        } else {
            var it = std.mem.tokenizeScalar(u8, path_val, ':');
            while (it.next()) |dir| {
                const s = try std.mem.concat(arena, u8, &.{ dir, "/", prog, "\x00" });
                try paths.append(arena, s[0 .. s.len - 1 :0].ptr);
            }
        }
        const dir: ?[:0]const u8 = if (cwd) |d| try arena.dupeSentinel(u8, d, 0) else null;

        const master: linux.fd_t = @intCast(try check(linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0)));
        errdefer _ = linux.close(master);
        var unlock: c_int = 0;
        _ = try check(linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&unlock)));
        var number: c_uint = 0;
        _ = try check(linux.ioctl(master, linux.T.IOCGPTN, @intFromPtr(&number)));
        var name: [32]u8 = undefined;
        const slave = try std.fmt.bufPrintSentinel(&name, "/dev/pts/{d}", .{number}, 0);
        const size = winSize(cols, lines);
        _ = try check(linux.ioctl(master, linux.T.IOCSWINSZ, @intFromPtr(&size)));

        const pid = try check(linux.fork());
        if (pid == 0) {
            _ = linux.setsid();
            const fd = check(linux.open(slave, .{ .ACCMODE = .RDWR }, 0)) catch linux.exit(126);
            _ = linux.ioctl(@intCast(fd), linux.T.IOCSCTTY, 0);
            for (0..3) |i| _ = linux.dup2(@intCast(fd), @intCast(i));
            if (fd > 2) _ = linux.close(@intCast(fd));
            if (dir) |d| _ = linux.chdir(d);
            for (paths.items) |p| _ = linux.execve(p, args, vars);
            linux.exit(127);
        }
        return .{ .gpa = gpa, .fd = master, .pid = @intCast(pid) };
    }

    pub fn resize(p: *Pty, cols: usize, lines: usize) void {
        const size = winSize(cols, lines);
        _ = linux.ioctl(p.fd, linux.T.IOCSWINSZ, @intFromPtr(&size));
    }

    /// Returns null when the program has closed the terminal.
    pub fn read(p: *Pty, buf: []u8) ?[]u8 {
        while (true) {
            const rc = linux.read(p.fd, buf.ptr, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => return if (rc == 0) null else buf[0..rc],
                .INTR => continue,
                else => return null,
            }
        }
    }

    /// Returns null when the program closes the terminal or `stop_fd` becomes readable.
    pub fn readOrStop(p: *Pty, buf: []u8, stop_fd: linux.fd_t) ?[]u8 {
        var fds = [2]linux.pollfd{
            .{ .fd = p.fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = stop_fd, .events = linux.POLL.IN, .revents = 0 },
        };
        while (true) {
            fds[0].revents = 0;
            fds[1].revents = 0;
            const prc = linux.poll(&fds, fds.len, -1);
            switch (linux.errno(prc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return null,
            }
            if ((fds[1].revents & linux.POLL.IN) != 0) return null;
            if ((fds[0].revents & linux.POLL.IN) != 0) {
                const rc = linux.read(p.fd, buf.ptr, buf.len);
                switch (linux.errno(rc)) {
                    .SUCCESS => return if (rc == 0) null else buf[0..rc],
                    .INTR => continue,
                    else => return null,
                }
            }
            if ((fds[0].revents & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) return null;
        }
    }

    pub fn write(p: *Pty, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const rc = linux.write(p.fd, rest.ptr, rest.len);
            switch (linux.errno(rc)) {
                .SUCCESS => rest = rest[rc..],
                .INTR => continue,
                else => return,
            }
        }
    }

    pub fn close(p: *Pty) i32 {
        _ = linux.close(p.fd);
        var status: u32 = 0;
        // Try non-blocking wait first; send SIGHUP, then escalate to SIGTERM / SIGKILL so window close never hangs.
        const first = linux.wait4(p.pid, @ptrCast(&status), linux.W.NOHANG, null);
        if (linux.errno(first) == .SUCCESS and first == 0) {
            _ = linux.kill(-p.pid, linux.SIG.HUP);
            _ = linux.kill(p.pid, linux.SIG.HUP);
            const ms_sleep: linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
            var waited: usize = 0;
            while (waited < 100) : (waited += 1) {
                const w = linux.wait4(p.pid, @ptrCast(&status), linux.W.NOHANG, null);
                if (linux.errno(w) != .SUCCESS or w != 0) break;
                _ = linux.nanosleep(&ms_sleep, null);
            }
            const chk1 = linux.wait4(p.pid, @ptrCast(&status), linux.W.NOHANG, null);
            if (linux.errno(chk1) == .SUCCESS and chk1 == 0) {
                _ = linux.kill(-p.pid, linux.SIG.TERM);
                _ = linux.kill(p.pid, linux.SIG.TERM);
                waited = 0;
                while (waited < 50) : (waited += 1) {
                    const w = linux.wait4(p.pid, @ptrCast(&status), linux.W.NOHANG, null);
                    if (linux.errno(w) != .SUCCESS or w != 0) break;
                    _ = linux.nanosleep(&ms_sleep, null);
                }
            }
            const chk2 = linux.wait4(p.pid, @ptrCast(&status), linux.W.NOHANG, null);
            if (linux.errno(chk2) == .SUCCESS and chk2 == 0) {
                _ = linux.kill(-p.pid, linux.SIG.KILL);
                _ = linux.kill(p.pid, linux.SIG.KILL);
                _ = linux.wait4(p.pid, @ptrCast(&status), 0, null);
            }
        }
        // WIFEXITED / WEXITSTATUS
        if ((status & 0x7f) == 0) return @intCast((status >> 8) & 0xff);
        return @intCast(128 + (status & 0x7f));
    }
};
