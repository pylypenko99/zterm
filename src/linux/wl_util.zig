//! Low-level Linux helpers for the Wayland frontend (timers, epoll, detached spawn, /proc cwd, session path).
const std = @import("std");
const linux = std.os.linux;
const core = @import("core");

pub fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn setTimerNs(fd: linux.fd_t, initial_ns: u64, interval_ns: u64) void {
    var spec: linux.itimerspec = .{
        .it_value = .{ .sec = @intCast(initial_ns / std.time.ns_per_s), .nsec = @intCast(initial_ns % std.time.ns_per_s) },
        .it_interval = .{ .sec = @intCast(interval_ns / std.time.ns_per_s), .nsec = @intCast(interval_ns % std.time.ns_per_s) },
    };
    _ = linux.timerfd_settime(fd, .{}, &spec, null);
}

pub fn disarmTimer(fd: linux.fd_t) void {
    setTimerNs(fd, 0, 0);
}

pub fn drainFd(fd: linux.fd_t) void {
    var buf: [64]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
    }
}

pub fn createEventFd() !linux.fd_t {
    const rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.EventFd;
    return @intCast(rc);
}

pub fn createTimerFd() !linux.fd_t {
    const rc = linux.timerfd_create(.MONOTONIC, .{ .NONBLOCK = true, .CLOEXEC = true });
    if (linux.errno(rc) != .SUCCESS) return error.TimerFd;
    return @intCast(rc);
}

pub fn epollAdd(epfd: linux.fd_t, fd: linux.fd_t) void {
    var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .fd = fd } };
    _ = linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, fd, &ev);
}

pub fn epollDel(epfd: linux.fd_t, fd: linux.fd_t) void {
    _ = linux.epoll_ctl(epfd, linux.EPOLL.CTL_DEL, fd, null);
}

pub fn readProcCwd(gpa: std.mem.Allocator, pid: i32) ?[]u8 {
    if (pid <= 0) return null;
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/cwd\x00", .{pid}) catch return null;
    const path_z: [*:0]const u8 = @ptrCast(path.ptr);
    var target: [4096]u8 = undefined;
    const rc = linux.readlink(path_z, &target, target.len);
    if (linux.errno(rc) != .SUCCESS or rc == 0) return null;
    return gpa.dupe(u8, target[0..rc]) catch null;
}

pub fn defaultSessionPath(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("XDG_STATE_HOME")) |sh| if (sh.len > 0) {
        return std.fmt.allocPrint(gpa, "{s}/zterm/session.txt", .{sh});
    };
    const home = env.get("HOME") orelse "/tmp";
    return std.fmt.allocPrint(gpa, "{s}/.local/state/zterm/session.txt", .{home});
}

pub fn kittyFileLoader(ctx: ?*anyopaque, path: []const u8, is_temp: bool, gpa: std.mem.Allocator) ?[]u8 {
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

pub fn spawnDetached(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, prog: []const u8, argv_slice: []const []const u8) void {
    spawnDetachedWithEnv(gpa, env, &.{}, prog, argv_slice);
}

pub fn spawnDetachedWithEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, extra_env: []const [2][]const u8, prog: []const u8, argv_slice: []const []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = arena.allocSentinel(?[*:0]const u8, argv_slice.len, null) catch return;
    for (argv_slice, 0..) |a, i| {
        const az = arena.dupeSentinel(u8, a, 0) catch return;
        args[i] = az.ptr;
    }
    var var_list: std.ArrayList(?[*:0]const u8) = .empty;
    for (env.keys(), env.values()) |k, x| {
        var overridden = false;
        for (extra_env) |ex| {
            if (std.mem.eql(u8, k, ex[0])) {
                overridden = true;
                break;
            }
        }
        if (overridden) continue;
        const s = std.mem.concat(arena, u8, &.{ k, "=", x, "\x00" }) catch return;
        var_list.append(arena, s[0 .. s.len - 1 :0].ptr) catch return;
    }
    for (extra_env) |ex| {
        const s = std.mem.concat(arena, u8, &.{ ex[0], "=", ex[1], "\x00" }) catch return;
        var_list.append(arena, s[0 .. s.len - 1 :0].ptr) catch return;
    }
    const vars = arena.allocSentinel(?[*:0]const u8, var_list.items.len, null) catch return;
    @memcpy(vars[0..var_list.items.len], var_list.items);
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
