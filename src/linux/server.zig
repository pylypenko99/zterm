//! Unix-domain socket daemon & IPC protocol for `zterm --server`, `--client`, and `zterm msg`.
const std = @import("std");
const linux = std.os.linux;

pub const msg_magic: u32 = 0x5A544D31; // "ZTM1"
pub const attach_magic: u32 = 0x5A544D32; // "ZTM2"
pub const spawn_profile_magic: u32 = 0x5A544D33; // "ZTM3"

pub fn isValidSessionName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |b| {
        if (b < 0x21 or b == 0x7f) return false;
    }
    return true;
}

pub const ClientRequest = union(enum) {
    spawn: struct {
        profile: ?[]u8 = null,
        cwd: ?[]u8 = null,
        argv: [][]u8 = &.{},
        env: [][]u8 = &.{},
    },
    attach: struct {
        name: []u8 = &.{},
        cwd: ?[]u8 = null,
        argv: [][]u8 = &.{},
        env: [][]u8 = &.{},
    },
    msg: struct {
        argv: [][]u8 = &.{},
    },

    pub fn deinit(r: *ClientRequest, gpa: std.mem.Allocator) void {
        switch (r.*) {
            .spawn => |sp| {
                if (sp.profile) |p| gpa.free(p);
                if (sp.cwd) |c| gpa.free(c);
                for (sp.argv) |a| gpa.free(a);
                if (sp.argv.len > 0) gpa.free(sp.argv);
                for (sp.env) |e| gpa.free(e);
                if (sp.env.len > 0) gpa.free(sp.env);
            },
            .attach => |at| {
                if (at.name.len > 0) gpa.free(at.name);
                if (at.cwd) |c| gpa.free(c);
                for (at.argv) |a| gpa.free(a);
                if (at.argv.len > 0) gpa.free(at.argv);
                for (at.env) |e| gpa.free(e);
                if (at.env.len > 0) gpa.free(at.env);
            },
            .msg => |m| {
                for (m.argv) |a| gpa.free(a);
                if (m.argv.len > 0) gpa.free(m.argv);
            },
        }
        r.* = .{ .spawn = .{} };
    }
};

pub fn defaultSocketPath(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    const rt = env.get("XDG_RUNTIME_DIR") orelse "/tmp";
    const disp = env.get("WAYLAND_DISPLAY") orelse "wayland-0";
    return std.fmt.allocPrint(gpa, "{s}/zterm-{s}.sock", .{ rt, disp });
}

pub fn defaultPidSocketPath(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    const rt = env.get("XDG_RUNTIME_DIR") orelse "/tmp";
    return std.fmt.allocPrint(gpa, "{s}/zterm-pid-{d}.sock", .{ rt, linux.getpid() });
}

fn makeAddr(path: []const u8) !linux.sockaddr.un {
    var addr = std.mem.zeroes(linux.sockaddr.un);
    addr.family = linux.AF.UNIX;
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);
    addr.path[path.len] = 0;
    return addr;
}

pub fn writeAll(fd: linux.fd_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.BrokenPipe;
                rest = rest[rc..];
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

pub fn readExact(fd: linux.fd_t, buf: []u8) !void {
    var got: usize = 0;
    while (got < buf.len) {
        const rc = linux.read(fd, buf.ptr + got, buf.len - got);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.EndOfStream;
                got += rc;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
}

fn writeStr(fd: linux.fd_t, s: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(s.len), .little);
    try writeAll(fd, &len);
    try writeAll(fd, s);
}

fn readStr(gpa: std.mem.Allocator, fd: linux.fd_t) ![]u8 {
    var len_buf: [4]u8 = undefined;
    try readExact(fd, &len_buf);
    const n = std.mem.readInt(u32, &len_buf, .little);
    if (n > 1 << 20) return error.TooLarge;
    const out = try gpa.alloc(u8, n);
    errdefer gpa.free(out);
    if (n > 0) try readExact(fd, out);
    return out;
}

pub fn listen(path: []const u8) !linux.fd_t {
    const path_z = try std.heap.page_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.page_allocator.free(path_z);
    _ = linux.unlink(path_z.ptr);

    const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return error.Socket;
    const fd: linux.fd_t = @intCast(fd_rc);
    errdefer _ = linux.close(fd);

    const addr = try makeAddr(path);
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.Bind;
    if (linux.errno(linux.listen(fd, 16)) != .SUCCESS) return error.Listen;
    return fd;
}

pub fn accept(listen_fd: linux.fd_t) ?linux.fd_t {
    const rc = linux.accept4(listen_fd, null, null, linux.SOCK.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

pub fn recvRequest(gpa: std.mem.Allocator, fd: linux.fd_t) !ClientRequest {
    var first: [4]u8 = undefined;
    try readExact(fd, &first);
    const word0 = std.mem.readInt(u32, &first, .little);
    if (word0 == msg_magic) {
        var argc_buf: [4]u8 = undefined;
        try readExact(fd, &argc_buf);
        const argc = std.mem.readInt(u32, &argc_buf, .little);
        if (argc > 1024) return error.TooLarge;
        var req: ClientRequest = .{ .msg = .{} };
        errdefer req.deinit(gpa);
        if (argc > 0) {
            req.msg.argv = try gpa.alloc([]u8, argc);
            @memset(req.msg.argv, &.{});
            for (req.msg.argv) |*a| a.* = try readStr(gpa, fd);
        }
        return req;
    }

    if (word0 == attach_magic) {
        const name = try readStr(gpa, fd);
        errdefer gpa.free(name);
        var hdr: [12]u8 = undefined;
        try readExact(fd, &hdr);
        const has_cwd = std.mem.readInt(u32, hdr[0..4], .little);
        const argc = std.mem.readInt(u32, hdr[4..8], .little);
        const envc = std.mem.readInt(u32, hdr[8..12], .little);
        if (argc > 4096 or envc > 4096) return error.TooLarge;

        var req: ClientRequest = .{ .attach = .{ .name = name } };
        errdefer {
            // `name` already freed by outer errdefer if we fail below before return; clear to avoid double-free.
            req.attach.name = &.{};
            req.deinit(gpa);
        }
        if (has_cwd != 0) req.attach.cwd = try readStr(gpa, fd);
        if (argc > 0) {
            req.attach.argv = try gpa.alloc([]u8, argc);
            @memset(req.attach.argv, &.{});
            for (req.attach.argv) |*a| a.* = try readStr(gpa, fd);
        }
        if (envc > 0) {
            req.attach.env = try gpa.alloc([]u8, envc);
            @memset(req.attach.env, &.{});
            for (req.attach.env) |*e| e.* = try readStr(gpa, fd);
        }
        return req;
    }

    if (word0 == spawn_profile_magic) {
        const profile = try readStr(gpa, fd);
        errdefer gpa.free(profile);
        var hdr: [12]u8 = undefined;
        try readExact(fd, &hdr);
        const has_cwd = std.mem.readInt(u32, hdr[0..4], .little);
        const argc = std.mem.readInt(u32, hdr[4..8], .little);
        const envc = std.mem.readInt(u32, hdr[8..12], .little);
        if (argc > 4096 or envc > 4096) return error.TooLarge;

        var req: ClientRequest = .{ .spawn = .{ .profile = profile } };
        errdefer {
            req.spawn.profile = null;
            req.deinit(gpa);
        }
        if (has_cwd != 0) req.spawn.cwd = try readStr(gpa, fd);
        if (argc > 0) {
            req.spawn.argv = try gpa.alloc([]u8, argc);
            @memset(req.spawn.argv, &.{});
            for (req.spawn.argv) |*a| a.* = try readStr(gpa, fd);
        }
        if (envc > 0) {
            req.spawn.env = try gpa.alloc([]u8, envc);
            @memset(req.spawn.env, &.{});
            for (req.spawn.env) |*e| e.* = try readStr(gpa, fd);
        }
        return req;
    }

    var rest: [8]u8 = undefined;
    try readExact(fd, &rest);
    const has_cwd = word0;
    const argc = std.mem.readInt(u32, rest[0..4], .little);
    const envc = std.mem.readInt(u32, rest[4..8], .little);
    if (argc > 4096 or envc > 4096) return error.TooLarge;

    var req: ClientRequest = .{ .spawn = .{} };
    errdefer req.deinit(gpa);
    if (has_cwd != 0) req.spawn.cwd = try readStr(gpa, fd);
    if (argc > 0) {
        req.spawn.argv = try gpa.alloc([]u8, argc);
        @memset(req.spawn.argv, &.{});
        for (req.spawn.argv) |*a| a.* = try readStr(gpa, fd);
    }
    if (envc > 0) {
        req.spawn.env = try gpa.alloc([]u8, envc);
        @memset(req.spawn.env, &.{});
        for (req.spawn.env) |*e| e.* = try readStr(gpa, fd);
    }
    return req;
}

pub fn sendExit(fd: linux.fd_t, code: i32) void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, code, .little);
    writeAll(fd, &buf) catch {};
    _ = linux.close(fd);
}

pub fn sendMsgReply(fd: linux.fd_t, ok: bool, body: []const u8) void {
    var hdr: [5]u8 = undefined;
    hdr[0] = if (ok) 0 else 1;
    std.mem.writeInt(u32, hdr[1..5], @intCast(body.len), .little);
    writeAll(fd, &hdr) catch {};
    if (body.len > 0) writeAll(fd, body) catch {};
    _ = linux.close(fd);
}

pub fn runClient(gpa: std.mem.Allocator, path: []const u8, argv: []const []const u8, env: *const std.process.Environ.Map) !u8 {
    return runClientWithProfile(gpa, path, null, argv, env);
}

pub fn runClientWithProfile(gpa: std.mem.Allocator, path: []const u8, profile: ?[]const u8, argv: []const []const u8, env: *const std.process.Environ.Map) !u8 {
    const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return error.Socket;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    const addr = try makeAddr(path);
    if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.Connect;

    if (profile) |pname| {
        var magic_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &magic_buf, spawn_profile_magic, .little);
        try writeAll(fd, &magic_buf);
        try writeStr(fd, pname);
    }

    var cwd_buf: [4096]u8 = undefined;
    const cwd_rc = linux.getcwd(&cwd_buf, cwd_buf.len);
    const cwd: ?[]const u8 = if (linux.errno(cwd_rc) == .SUCCESS) std.mem.sliceTo(&cwd_buf, 0) else null;

    var hdr: [12]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], if (cwd != null) 1 else 0, .little);
    std.mem.writeInt(u32, hdr[4..8], @intCast(argv.len), .little);
    std.mem.writeInt(u32, hdr[8..12], @intCast(env.count()), .little);
    try writeAll(fd, &hdr);
    if (cwd) |d| try writeStr(fd, d);
    for (argv) |a| try writeStr(fd, a);
    for (env.keys(), env.values()) |k, v| {
        const kv = try std.fmt.allocPrint(gpa, "{s}={s}", .{ k, v });
        defer gpa.free(kv);
        try writeStr(fd, kv);
    }

    var reply: [4]u8 = undefined;
    try readExact(fd, &reply);
    const code = std.mem.readInt(i32, &reply, .little);
    return @intCast(std.math.clamp(code, 0, 255));
}

pub fn runAttachClient(gpa: std.mem.Allocator, path: []const u8, name: []const u8, argv: []const []const u8, env: *const std.process.Environ.Map) !u8 {
    if (!isValidSessionName(name)) return error.InvalidSessionName;
    const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return error.Socket;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    const addr = try makeAddr(path);
    if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.Connect;

    var magic_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &magic_buf, attach_magic, .little);
    try writeAll(fd, &magic_buf);
    try writeStr(fd, name);

    var cwd_buf: [4096]u8 = undefined;
    const cwd_rc = linux.getcwd(&cwd_buf, cwd_buf.len);
    const cwd: ?[]const u8 = if (linux.errno(cwd_rc) == .SUCCESS) std.mem.sliceTo(&cwd_buf, 0) else null;

    var hdr: [12]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], if (cwd != null) 1 else 0, .little);
    std.mem.writeInt(u32, hdr[4..8], @intCast(argv.len), .little);
    std.mem.writeInt(u32, hdr[8..12], @intCast(env.count()), .little);
    try writeAll(fd, &hdr);
    if (cwd) |d| try writeStr(fd, d);
    for (argv) |a| try writeStr(fd, a);
    for (env.keys(), env.values()) |k, v| {
        const kv = try std.fmt.allocPrint(gpa, "{s}={s}", .{ k, v });
        defer gpa.free(kv);
        try writeStr(fd, kv);
    }

    var reply: [4]u8 = undefined;
    try readExact(fd, &reply);
    const code = std.mem.readInt(i32, &reply, .little);
    return @intCast(std.math.clamp(code, 0, 255));
}

pub const MsgReply = struct { ok: bool, body: []u8 };

pub fn runMsg(gpa: std.mem.Allocator, path: []const u8, argv: []const []const u8) !MsgReply {
    const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return error.Socket;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    const addr = try makeAddr(path);
    if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.Connect;

    var hdr: [8]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], msg_magic, .little);
    std.mem.writeInt(u32, hdr[4..8], @intCast(argv.len), .little);
    try writeAll(fd, &hdr);
    for (argv) |a| try writeStr(fd, a);

    var rhdr: [5]u8 = undefined;
    try readExact(fd, &rhdr);
    const ok = rhdr[0] == 0;
    const n = std.mem.readInt(u32, rhdr[1..5], .little);
    if (n > 16 << 20) return error.TooLarge;
    const body = try gpa.alloc(u8, n);
    errdefer gpa.free(body);
    if (n > 0) try readExact(fd, body);
    return .{ .ok = ok, .body = body };
}

test "isValidSessionName and socketpair round-trips for spawn, attach, and msg" {
    const gpa = std.testing.allocator;
    try std.testing.expect(isValidSessionName("work"));
    try std.testing.expect(isValidSessionName("dev-1_ssh.main"));
    try std.testing.expect(!isValidSessionName(""));
    try std.testing.expect(!isValidSessionName("has space"));
    try std.testing.expect(!isValidSessionName("bad\nname"));
    const too_long: [65]u8 = @splat('a');
    try std.testing.expect(!isValidSessionName(&too_long));

    // Attach request round-trip
    {
        var fds: [2]linux.fd_t = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
        defer _ = linux.close(fds[0]);
        defer _ = linux.close(fds[1]);

        var magic: [4]u8 = undefined;
        std.mem.writeInt(u32, &magic, attach_magic, .little);
        try writeAll(fds[0], &magic);
        try writeStr(fds[0], "work");
        var hdr: [12]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], 1, .little);
        std.mem.writeInt(u32, hdr[4..8], 2, .little);
        std.mem.writeInt(u32, hdr[8..12], 1, .little);
        try writeAll(fds[0], &hdr);
        try writeStr(fds[0], "/tmp");
        try writeStr(fds[0], "/bin/sh");
        try writeStr(fds[0], "-l");
        try writeStr(fds[0], "FOO=bar");

        var req = try recvRequest(gpa, fds[1]);
        defer req.deinit(gpa);
        try std.testing.expectEqualStrings("work", req.attach.name);
        try std.testing.expectEqualStrings("/tmp", req.attach.cwd.?);
        try std.testing.expectEqual(@as(usize, 2), req.attach.argv.len);
        try std.testing.expectEqualStrings("FOO=bar", req.attach.env[0]);
    }

    // Spawn request round-trip
    {
        var fds: [2]linux.fd_t = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
        defer _ = linux.close(fds[0]);
        defer _ = linux.close(fds[1]);

        var hdr: [12]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], 0, .little);
        std.mem.writeInt(u32, hdr[4..8], 1, .little);
        std.mem.writeInt(u32, hdr[8..12], 0, .little);
        try writeAll(fds[0], &hdr);
        try writeStr(fds[0], "htop");

        var req = try recvRequest(gpa, fds[1]);
        defer req.deinit(gpa);
        try std.testing.expectEqual(@as(?[]u8, null), req.spawn.cwd);
        try std.testing.expectEqualStrings("htop", req.spawn.argv[0]);
    }

    // Spawn request with profile round-trip
    {
        var fds: [2]linux.fd_t = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
        defer _ = linux.close(fds[0]);
        defer _ = linux.close(fds[1]);

        var magic: [4]u8 = undefined;
        std.mem.writeInt(u32, &magic, spawn_profile_magic, .little);
        try writeAll(fds[0], &magic);
        try writeStr(fds[0], "dev");
        var hdr: [12]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], 1, .little);
        std.mem.writeInt(u32, hdr[4..8], 0, .little);
        std.mem.writeInt(u32, hdr[8..12], 0, .little);
        try writeAll(fds[0], &hdr);
        try writeStr(fds[0], "/src");

        var req = try recvRequest(gpa, fds[1]);
        defer req.deinit(gpa);
        try std.testing.expectEqualStrings("dev", req.spawn.profile.?);
        try std.testing.expectEqualStrings("/src", req.spawn.cwd.?);
    }

    // Msg request round-trip
    {
        var fds: [2]linux.fd_t = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
        defer _ = linux.close(fds[0]);
        defer _ = linux.close(fds[1]);

        var hdr: [8]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], msg_magic, .little);
        std.mem.writeInt(u32, hdr[4..8], 2, .little);
        try writeAll(fds[0], &hdr);
        try writeStr(fds[0], "detach");
        try writeStr(fds[0], "work");

        var req = try recvRequest(gpa, fds[1]);
        defer req.deinit(gpa);
        try std.testing.expectEqualStrings("detach", req.msg.argv[0]);
        try std.testing.expectEqualStrings("work", req.msg.argv[1]);
    }
}
