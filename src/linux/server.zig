//! Unix-domain socket daemon & IPC protocol for `zterm --server`, `--client`, and `zterm msg`.
const std = @import("std");
const linux = std.os.linux;

pub const msg_magic: u32 = 0x5A544D31; // "ZTM1"

pub const ClientRequest = union(enum) {
    spawn: struct {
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
                if (sp.cwd) |c| gpa.free(c);
                for (sp.argv) |a| gpa.free(a);
                if (sp.argv.len > 0) gpa.free(sp.argv);
                for (sp.env) |e| gpa.free(e);
                if (sp.env.len > 0) gpa.free(sp.env);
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
    const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return error.Socket;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    const addr = try makeAddr(path);
    if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.Connect;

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
