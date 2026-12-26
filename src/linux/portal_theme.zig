//! Monitors `org.freedesktop.portal.Settings` (`color-scheme`) via `gdbus`
//! so `modules.theme.mode = "auto"` follows the desktop dark/light preference.
const std = @import("std");
const linux = std.os.linux;

/// Parses one line of `gdbus call` or `gdbus monitor` output for
/// `org.freedesktop.appearance` / `color-scheme`.
/// Returns: `true` for dark (1), `false` for light (2), `null` for 0 or unrelated lines.
pub fn parseColorSchemeLine(line: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;

    // `gdbus call` prints: (<<uint32 1>>,)
    if (std.mem.startsWith(u8, trimmed, "(<<")) {
        return parseUint32Value(trimmed);
    }

    // `gdbus monitor` prints lines containing both namespace and key:
    // ... SettingChanged ('org.freedesktop.appearance', 'color-scheme', <uint32 1>)
    if (std.mem.find(u8, trimmed, "org.freedesktop.appearance") != null and
        std.mem.find(u8, trimmed, "color-scheme") != null)
    {
        return parseUint32Value(trimmed);
    }
    return null;
}

fn parseUint32Value(s: []const u8) ?bool {
    const idx = std.mem.find(u8, s, "uint32 ") orelse return null;
    const after = s[idx + "uint32 ".len ..];
    var end: usize = 0;
    while (end < after.len and std.ascii.isDigit(after[end])) : (end += 1) {}
    if (end == 0) return null;
    const val = std.fmt.parseInt(u32, after[0..end], 10) catch return null;
    return switch (val) {
        1 => true, // prefer-dark
        2 => false, // prefer-light
        else => null, // 0 = no preference
    };
}

pub const PollResult = struct {
    is_dark: ?bool = null,
    eof: bool = false,
};

pub const PortalTheme = struct {
    fd: linux.fd_t = -1,
    child_pid: i32 = -1,
    buf: [1024]u8 = undefined,
    len: usize = 0,

    pub fn active(pt: *const PortalTheme) bool {
        return pt.fd >= 0;
    }

    pub fn start(pt: *PortalTheme, gpa: std.mem.Allocator, env: *const std.process.Environ.Map) bool {
        if (pt.fd >= 0) return true;
        var fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return false;
        const rfd = fds[0];
        const wfd = fds[1];

        // Make read end non-blocking so epoll drains never stall.
        const fl_rc = linux.fcntl(rfd, linux.F.GETFL, 0);
        if (linux.errno(fl_rc) == .SUCCESS) {
            const nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
            _ = linux.fcntl(rfd, linux.F.SETFL, fl_rc | nonblock);
        }

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const script =
            "gdbus call --session --dest org.freedesktop.portal.Desktop " ++
            "--object-path /org/freedesktop/portal/desktop " ++
            "--method org.freedesktop.portal.Settings.Read " ++
            "org.freedesktop.appearance color-scheme 2>/dev/null; " ++
            "exec gdbus monitor --session --dest org.freedesktop.portal.Desktop " ++
            "--object-path /org/freedesktop/portal/desktop 2>/dev/null";
        const argv_slice = [_][]const u8{ "/bin/sh", "-c", script };
        const argv = arena.allocSentinel(?[*:0]const u8, argv_slice.len, null) catch {
            _ = linux.close(rfd);
            _ = linux.close(wfd);
            return false;
        };
        for (argv_slice, 0..) |a, i| {
            const az = arena.dupeSentinel(u8, a, 0) catch {
                _ = linux.close(rfd);
                _ = linux.close(wfd);
                return false;
            };
            argv[i] = az.ptr;
        }
        const envp = arena.allocSentinel(?[*:0]const u8, env.count(), null) catch {
            _ = linux.close(rfd);
            _ = linux.close(wfd);
            return false;
        };
        for (envp, env.keys(), env.values()) |*dst, k, v| {
            const s = std.mem.concat(arena, u8, &.{ k, "=", v, "\x00" }) catch {
                _ = linux.close(rfd);
                _ = linux.close(wfd);
                return false;
            };
            dst.* = s[0 .. s.len - 1 :0].ptr;
        }

        const pid_rc = linux.fork();
        if (linux.errno(pid_rc) != .SUCCESS) {
            _ = linux.close(rfd);
            _ = linux.close(wfd);
            return false;
        }
        if (pid_rc == 0) {
            // Ask kernel to terminate child if zterm exits unexpectedly.
            _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.TERM), 0, 0, 0);
            _ = linux.close(rfd);
            _ = linux.dup2(wfd, 1);
            if (wfd > 2) _ = linux.close(wfd);
            const null_rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
            if (linux.errno(null_rc) == .SUCCESS) {
                const nfd: linux.fd_t = @intCast(null_rc);
                _ = linux.dup2(nfd, 0);
                _ = linux.dup2(nfd, 2);
                if (nfd > 2) _ = linux.close(nfd);
            }
            _ = linux.execve("/bin/sh", argv, envp);
            linux.exit(127);
        }
        _ = linux.close(wfd);
        pt.fd = rfd;
        pt.child_pid = @intCast(pid_rc);
        pt.len = 0;
        return true;
    }

    pub fn pollRead(pt: *PortalTheme) PollResult {
        var res: PollResult = .{};
        if (pt.fd < 0) {
            res.eof = true;
            return res;
        }
        while (true) {
            if (pt.len >= pt.buf.len) pt.len = 0;
            const rc = linux.read(pt.fd, pt.buf[pt.len..].ptr, pt.buf.len - pt.len);
            const err = linux.errno(rc);
            if (err == .AGAIN) break;
            if (err == .INTR) continue;
            if (err != .SUCCESS or rc == 0) {
                res.eof = true;
                break;
            }
            pt.len += rc;
            while (std.mem.findScalar(u8, pt.buf[0..pt.len], '\n')) |nl| {
                const line = pt.buf[0..nl];
                if (parseColorSchemeLine(line)) |dark| {
                    res.is_dark = dark;
                }
                const rem = pt.len - (nl + 1);
                if (rem > 0) std.mem.copyForwards(u8, pt.buf[0..rem], pt.buf[nl + 1 .. pt.len]);
                pt.len = rem;
            }
        }
        return res;
    }

    pub fn stop(pt: *PortalTheme) void {
        if (pt.fd >= 0) {
            _ = linux.close(pt.fd);
            pt.fd = -1;
        }
        if (pt.child_pid > 0) {
            _ = linux.kill(pt.child_pid, linux.SIG.TERM);
            var status: i32 = 0;
            _ = linux.wait4(pt.child_pid, &status, 0, null);
            pt.child_pid = -1;
        }
        pt.len = 0;
    }
};

test "parseColorSchemeLine handles gdbus call and monitor output" {
    try std.testing.expectEqual(@as(?bool, true), parseColorSchemeLine("(<<uint32 1>>,)"));
    try std.testing.expectEqual(@as(?bool, false), parseColorSchemeLine("(<<uint32 2>>,)"));
    try std.testing.expectEqual(@as(?bool, null), parseColorSchemeLine("(<<uint32 0>>,)"));
    try std.testing.expectEqual(@as(?bool, null), parseColorSchemeLine(""));
    try std.testing.expectEqual(
        @as(?bool, true),
        parseColorSchemeLine("/org/freedesktop/portal/desktop: org.freedesktop.portal.Settings.SettingChanged ('org.freedesktop.appearance', 'color-scheme', <uint32 1>)"),
    );
    try std.testing.expectEqual(
        @as(?bool, false),
        parseColorSchemeLine("/org/freedesktop/portal/desktop: org.freedesktop.portal.Settings.SettingChanged ('org.freedesktop.appearance', 'color-scheme', <uint32 2>)"),
    );
    try std.testing.expectEqual(
        @as(?bool, null),
        parseColorSchemeLine("/org/freedesktop/portal/desktop: org.freedesktop.portal.Settings.SettingChanged ('org.freedesktop.appearance', 'color-scheme', <uint32 0>)"),
    );
    try std.testing.expectEqual(
        @as(?bool, null),
        parseColorSchemeLine("/org/freedesktop/portal/desktop: org.freedesktop.portal.Settings.SettingChanged ('org.gnome.desktop.interface', 'font-name', <'Sans 11'>)"),
    );
}
