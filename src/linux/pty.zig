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
        // Everything is prepared before fork: the child may only make system calls.
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const args = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (args, argv) |*a, s| a.* = (try arena.dupeSentinel(u8, s, 0)).ptr;
        const vars = try arena.allocSentinel(?[*:0]const u8, env.count(), null);
        for (vars, env.keys(), env.values()) |*v, k, x| {
            const s = try std.mem.concat(arena, u8, &.{ k, "=", x, "\x00" });
            v.* = s[0 .. s.len - 1 :0].ptr;
        }
        var paths: std.ArrayList([*:0]const u8) = .empty;
        if (std.mem.findScalar(u8, argv[0], '/') != null) {
            try paths.append(arena, args[0].?);
        } else {
            var it = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "/usr/bin:/bin", ':');
            while (it.next()) |dir| {
                const s = try std.mem.concat(arena, u8, &.{ dir, "/", argv[0], "\x00" });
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

    /// Hangs up and collects the child. A program that ignores the hangup is left running,
    /// so that it cannot block the caller.
    pub fn close(p: *Pty) void {
        _ = linux.close(p.fd);
        const step_ms = 5;
        var waited: usize = 0;
        while (true) {
            var status: i32 = 0;
            const rc = linux.wait4(p.pid, &status, linux.W.NOHANG, null);
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc != 0) return,
                .INTR => {},
                else => return,
            }
            if (waited >= close_timeout_ms) return;
            const pause: linux.timespec = .{ .sec = 0, .nsec = step_ms * std.time.ns_per_ms };
            _ = linux.nanosleep(&pause, null);
            waited += step_ms;
        }
    }

    const close_timeout_ms = 200;
};

fn testSpawn(env: *const std.process.Environ.Map, script: []const u8) !Pty {
    return Pty.spawn(std.testing.allocator, env, &.{ "/bin/sh", "-c", script }, null, 80, 24);
}

test "output, size and exit of a program" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("GREETING", "hello");
    var p = try testSpawn(&env, "echo $GREETING; stty size");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var buf: [256]u8 = undefined;
    while (p.read(&buf)) |s| try out.appendSlice(std.testing.allocator, s);
    p.close();
    try std.testing.expectEqualStrings("hello\r\n24 80\r\n", out.items);
    // The child was collected, so there is nothing left to wait for.
    var status: i32 = 0;
    try std.testing.expectEqual(.CHILD, linux.errno(linux.wait4(p.pid, &status, linux.W.NOHANG, null)));
}

test "close does not wait for a program that ignores the hangup" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var p = try testSpawn(&env, "trap '' HUP; echo ready; while :; do :; done");
    var buf: [64]u8 = undefined;
    try std.testing.expect(p.read(&buf) != null);
    p.close();
    // Still running: the wait gave up instead of seeing it exit.
    var status: i32 = 0;
    try std.testing.expectEqual(0, linux.wait4(p.pid, &status, linux.W.NOHANG, null));
    _ = linux.kill(p.pid, .KILL);
    _ = linux.wait4(p.pid, &status, 0, null);
}
