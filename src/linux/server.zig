//! Unix-domain socket daemon protocol for `zterm --server` and `zterm --client`.
const std = @import("std");
const linux = std.os.linux;

pub const ClientRequest = struct {
    cwd: ?[]u8 = null,
    argv: [][]u8 = &.{},
    env: [][]u8 = &.{},

    pub fn deinit(r: *ClientRequest, gpa: std.mem.Allocator) void {
        if (r.cwd) |c| gpa.free(c);
        for (r.argv) |a| gpa.free(a);
        if (r.argv.len > 0) gpa.free(r.argv);
        for (r.env) |e| gpa.free(e);
        if (r.env.len > 0) gpa.free(r.env);
        r.* = .{};
    }
};

pub fn defaultSocketPath(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    const rt = env.get("XDG_RUNTIME_DIR") orelse "/tmp";
    const disp = env.get("WAYLAND_DISPLAY") orelse "wayland-0";
    return std.fmt.allocPrint(gpa, "{s}/zterm-{s}.sock", .{ rt, disp });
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
    var hdr: [12]u8 = undefined;
    try readExact(fd, &hdr);
    const has_cwd = std.mem.readInt(u32, hdr[0..4], .little);
    const argc = std.mem.readInt(u32, hdr[4..8], .little);
    const envc = std.mem.readInt(u32, hdr[8..12], .little);
    if (argc > 4096 or envc > 4096) return error.TooLarge;

    var req: ClientRequest = .{};
    errdefer req.deinit(gpa);
    if (has_cwd != 0) req.cwd = try readStr(gpa, fd);
    if (argc > 0) {
        req.argv = try gpa.alloc([]u8, argc);
        @memset(req.argv, &.{});
        for (req.argv) |*a| a.* = try readStr(gpa, fd);
    }
    if (envc > 0) {
        req.env = try gpa.alloc([]u8, envc);
        @memset(req.env, &.{});
        for (req.env) |*e| e.* = try readStr(gpa, fd);
    }
    return req;
}

pub fn sendExit(fd: linux.fd_t, code: i32) void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, code, .little);
    writeAll(fd, &buf) catch {};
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
