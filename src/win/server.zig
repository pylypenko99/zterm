//! Windows Named Pipe daemon & IPC protocol for `zterm --server`, `--client`, and `zterm msg`.
//! Wire protocol is identical to `src/linux/server.zig`.
const std = @import("std");
const c = @import("c");

pub const msg_magic: u32 = 0x5A544D31; // "ZTM1"
pub const attach_magic: u32 = 0x5A544D32; // "ZTM2"
pub const spawn_profile_magic: u32 = 0x5A544D33; // "ZTM3"

const pipe_prefix = "\\\\.\\pipe\\";

pub fn isValidSessionName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |b| {
        if (b < 0x21 or b == 0x7f) return false;
    }
    return true;
}

pub fn normalizePipeName(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, raw, pipe_prefix)) return gpa.dupe(u8, raw);
    var out = try gpa.alloc(u8, pipe_prefix.len + raw.len);
    @memcpy(out[0..pipe_prefix.len], pipe_prefix);
    for (raw, pipe_prefix.len..) |b, i| {
        out[i] = if (b == '/' or b == '\\' or b == ':' or b == ' ') '_' else b;
    }
    return out;
}

pub fn defaultPipeName(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    const user = env.get("USERNAME") orelse "user";
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(gpa);
    for (user) |b| {
        const ok = std.ascii.isAlphanumeric(b) or b == '-' or b == '_';
        try clean.append(gpa, if (ok) b else '_');
    }
    if (clean.items.len == 0) try clean.appendSlice(gpa, "user");
    return std.fmt.allocPrint(gpa, "{s}zterm-{s}", .{ pipe_prefix, clean.items });
}

pub fn defaultPidPipeName(gpa: std.mem.Allocator) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}zterm-pid-{d}", .{ pipe_prefix, c.GetCurrentProcessId() });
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
                if (sp.cwd) |d| gpa.free(d);
                for (sp.argv) |a| gpa.free(a);
                if (sp.argv.len > 0) gpa.free(sp.argv);
                for (sp.env) |e| gpa.free(e);
                if (sp.env.len > 0) gpa.free(sp.env);
            },
            .attach => |at| {
                if (at.name.len > 0) gpa.free(at.name);
                if (at.cwd) |d| gpa.free(d);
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

pub const MsgReply = struct { ok: bool, body: []u8 };

pub fn writeAllHandle(h: c.HANDLE, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        var n: c.DWORD = 0;
        const chunk: c.DWORD = @intCast(@min(rest.len, 65536));
        if (c.WriteFile(h, rest.ptr, chunk, &n, null) == 0 or n == 0) return error.WriteFailed;
        rest = rest[n..];
    }
}

pub fn readExactHandle(h: c.HANDLE, dst: []u8) !void {
    var got: usize = 0;
    while (got < dst.len) {
        var n: c.DWORD = 0;
        const chunk: c.DWORD = @intCast(@min(dst.len - got, 65536));
        if (c.ReadFile(h, dst.ptr + got, chunk, &n, null) == 0 or n == 0) return error.UnexpectedEof;
        got += n;
    }
}

fn appendU32(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

fn appendStr(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    try appendU32(out, gpa, @intCast(s.len));
    try out.appendSlice(gpa, s);
}

fn appendKvStr(out: *std.ArrayList(u8), gpa: std.mem.Allocator, k: []const u8, v: []const u8) !void {
    try appendU32(out, gpa, @intCast(k.len + 1 + v.len));
    try out.appendSlice(gpa, k);
    try out.append(gpa, '=');
    try out.appendSlice(gpa, v);
}

const BufReader = struct {
    h: c.HANDLE,
    buf: [8192]u8 = undefined,
    pos: usize = 0,
    len: usize = 0,

    fn readExact(r: *BufReader, dst: []u8) !void {
        var got: usize = 0;
        while (got < dst.len) {
            if (r.pos < r.len) {
                const avail = r.len - r.pos;
                const take = @min(avail, dst.len - got);
                @memcpy(dst[got .. got + take], r.buf[r.pos .. r.pos + take]);
                r.pos += take;
                got += take;
                continue;
            }
            const rem = dst.len - got;
            if (rem >= r.buf.len) {
                try readExactHandle(r.h, dst[got..]);
                return;
            }
            var n: c.DWORD = 0;
            if (c.ReadFile(r.h, &r.buf, @intCast(r.buf.len), &n, null) == 0 or n == 0) return error.UnexpectedEof;
            r.pos = 0;
            r.len = n;
        }
    }

    fn readU32(r: *BufReader) !u32 {
        var b: [4]u8 = undefined;
        try r.readExact(&b);
        return std.mem.readInt(u32, &b, .little);
    }

    fn readStr(r: *BufReader, gpa: std.mem.Allocator) ![]u8 {
        const n = try r.readU32();
        if (n > 1024 * 1024) return error.TooLarge;
        const s = try gpa.alloc(u8, n);
        errdefer gpa.free(s);
        if (n > 0) try r.readExact(s);
        return s;
    }
};

pub fn recvRequest(gpa: std.mem.Allocator, h: c.HANDLE) !ClientRequest {
    var br: BufReader = .{ .h = h };
    const word0 = try br.readU32();
    if (word0 == msg_magic) {
        const argc = try br.readU32();
        if (argc > 1024) return error.TooLarge;
        var req: ClientRequest = .{ .msg = .{} };
        errdefer req.deinit(gpa);
        if (argc > 0) {
            req.msg.argv = try gpa.alloc([]u8, argc);
            @memset(req.msg.argv, &.{});
            for (req.msg.argv) |*a| a.* = try br.readStr(gpa);
        }
        return req;
    }
    if (word0 == attach_magic) {
        const name = try br.readStr(gpa);
        errdefer gpa.free(name);
        const has_cwd = try br.readU32();
        const argc = try br.readU32();
        const envc = try br.readU32();
        if (argc > 4096 or envc > 4096) return error.TooLarge;
        var req: ClientRequest = .{ .attach = .{ .name = name } };
        errdefer {
            req.attach.name = &.{};
            req.deinit(gpa);
        }
        if (has_cwd != 0) req.attach.cwd = try br.readStr(gpa);
        if (argc > 0) {
            req.attach.argv = try gpa.alloc([]u8, argc);
            @memset(req.attach.argv, &.{});
            for (req.attach.argv) |*a| a.* = try br.readStr(gpa);
        }
        if (envc > 0) {
            req.attach.env = try gpa.alloc([]u8, envc);
            @memset(req.attach.env, &.{});
            for (req.attach.env) |*e| e.* = try br.readStr(gpa);
        }
        return req;
    }
    if (word0 == spawn_profile_magic) {
        const profile = try br.readStr(gpa);
        errdefer gpa.free(profile);
        const has_cwd = try br.readU32();
        const argc = try br.readU32();
        const envc = try br.readU32();
        if (argc > 4096 or envc > 4096) return error.TooLarge;
        var req: ClientRequest = .{ .spawn = .{ .profile = profile } };
        errdefer {
            req.spawn.profile = null;
            req.deinit(gpa);
        }
        if (has_cwd != 0) req.spawn.cwd = try br.readStr(gpa);
        if (argc > 0) {
            req.spawn.argv = try gpa.alloc([]u8, argc);
            @memset(req.spawn.argv, &.{});
            for (req.spawn.argv) |*a| a.* = try br.readStr(gpa);
        }
        if (envc > 0) {
            req.spawn.env = try gpa.alloc([]u8, envc);
            @memset(req.spawn.env, &.{});
            for (req.spawn.env) |*e| e.* = try br.readStr(gpa);
        }
        return req;
    }
    const has_cwd = word0;
    const argc = try br.readU32();
    const envc = try br.readU32();
    if (argc > 4096 or envc > 4096) return error.TooLarge;
    var req: ClientRequest = .{ .spawn = .{} };
    errdefer req.deinit(gpa);
    if (has_cwd != 0) req.spawn.cwd = try br.readStr(gpa);
    if (argc > 0) {
        req.spawn.argv = try gpa.alloc([]u8, argc);
        @memset(req.spawn.argv, &.{});
        for (req.spawn.argv) |*a| a.* = try br.readStr(gpa);
    }
    if (envc > 0) {
        req.spawn.env = try gpa.alloc([]u8, envc);
        @memset(req.spawn.env, &.{});
        for (req.spawn.env) |*e| e.* = try br.readStr(gpa);
    }
    return req;
}

fn closeServerPipe(h: c.HANDLE) void {
    _ = c.FlushFileBuffers(h);
    _ = c.DisconnectNamedPipe(h);
    _ = c.CloseHandle(h);
}

pub fn sendExit(h: c.HANDLE, code: i32) void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, code, .little);
    writeAllHandle(h, &buf) catch {};
    closeServerPipe(h);
}

pub fn sendMsgReply(h: c.HANDLE, ok: bool, body: []const u8) void {
    var hdr: [5]u8 = undefined;
    hdr[0] = if (ok) 0 else 1;
    std.mem.writeInt(u32, hdr[1..5], @intCast(body.len), .little);
    writeAllHandle(h, &hdr) catch {};
    if (body.len > 0) writeAllHandle(h, body) catch {};
    closeServerPipe(h);
}

fn openClientPipe(gpa: std.mem.Allocator, raw_name: []const u8) !c.HANDLE {
    const norm = try normalizePipeName(gpa, raw_name);
    defer gpa.free(norm);
    const wname = try std.unicode.utf8ToUtf16LeAllocZ(gpa, norm);
    defer gpa.free(wname);

    var attempts: usize = 0;
    while (attempts < 10) : (attempts += 1) {
        const h = c.CreateFileW(
            wname.ptr,
            c.GENERIC_READ | c.GENERIC_WRITE,
            0,
            null,
            c.OPEN_EXISTING,
            0,
            null,
        );
        if (h != c.INVALID_HANDLE_VALUE and h != null) return h;
        const err = c.GetLastError();
        if (err == c.ERROR_PIPE_BUSY) {
            _ = c.WaitNamedPipeW(wname.ptr, 2000);
            continue;
        }
        return error.ConnectFailed;
    }
    return error.PipeBusy;
}

fn getCurrentCwdUtf8(gpa: std.mem.Allocator) ?[]u8 {
    var buf: [32768]u16 = undefined;
    const n = c.GetCurrentDirectoryW(buf.len, &buf);
    if (n == 0 or n >= buf.len) return null;
    return std.unicode.utf16LeToUtf8Alloc(gpa, buf[0..n]) catch null;
}

pub fn runMsg(gpa: std.mem.Allocator, pipe_name: []const u8, argv: []const []const u8) !MsgReply {
    const h = try openClientPipe(gpa, pipe_name);
    defer _ = c.CloseHandle(h);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try appendU32(&out, gpa, msg_magic);
    try appendU32(&out, gpa, @intCast(argv.len));
    for (argv) |a| try appendStr(&out, gpa, a);
    try writeAllHandle(h, out.items);

    var hdr: [5]u8 = undefined;
    try readExactHandle(h, &hdr);
    const ok = hdr[0] == 0;
    const blen = std.mem.readInt(u32, hdr[1..5], .little);
    if (blen > 16 * 1024 * 1024) return error.TooLarge;
    const body = try gpa.alloc(u8, blen);
    errdefer gpa.free(body);
    if (blen > 0) try readExactHandle(h, body);
    return .{ .ok = ok, .body = body };
}

pub fn runClientWithOptions(
    gpa: std.mem.Allocator,
    pipe_name: []const u8,
    profile: ?[]const u8,
    cwd_override: ?[]const u8,
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
) !u8 {
    const h = try openClientPipe(gpa, pipe_name);
    defer _ = c.CloseHandle(h);

    const cwd_owned = if (cwd_override == null) getCurrentCwdUtf8(gpa) else null;
    defer if (cwd_owned) |d| gpa.free(d);
    const cwd = cwd_override orelse cwd_owned;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    if (profile) |prof| {
        try appendU32(&out, gpa, spawn_profile_magic);
        try appendStr(&out, gpa, prof);
    }
    try appendU32(&out, gpa, if (cwd != null) 1 else 0);
    try appendU32(&out, gpa, @intCast(argv.len));
    try appendU32(&out, gpa, @intCast(env.count()));
    if (cwd) |d| try appendStr(&out, gpa, d);
    for (argv) |a| try appendStr(&out, gpa, a);
    for (env.keys(), env.values()) |k, v| try appendKvStr(&out, gpa, k, v);
    try writeAllHandle(h, out.items);

    var code_buf: [4]u8 = undefined;
    readExactHandle(h, &code_buf) catch return 0;
    const code = std.mem.readInt(i32, &code_buf, .little);
    return @intCast(std.math.clamp(code, 0, 255));
}

pub fn runAttachClientWithCwd(
    gpa: std.mem.Allocator,
    pipe_name: []const u8,
    session_name: []const u8,
    cwd_override: ?[]const u8,
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
) !u8 {
    const h = try openClientPipe(gpa, pipe_name);
    defer _ = c.CloseHandle(h);

    const cwd_owned = if (cwd_override == null) getCurrentCwdUtf8(gpa) else null;
    defer if (cwd_owned) |d| gpa.free(d);
    const cwd = cwd_override orelse cwd_owned;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try appendU32(&out, gpa, attach_magic);
    try appendStr(&out, gpa, session_name);
    try appendU32(&out, gpa, if (cwd != null) 1 else 0);
    try appendU32(&out, gpa, @intCast(argv.len));
    try appendU32(&out, gpa, @intCast(env.count()));
    if (cwd) |d| try appendStr(&out, gpa, d);
    for (argv) |a| try appendStr(&out, gpa, a);
    for (env.keys(), env.values()) |k, v| try appendKvStr(&out, gpa, k, v);
    try writeAllHandle(h, out.items);

    var code_buf: [4]u8 = undefined;
    readExactHandle(h, &code_buf) catch return 0;
    const code = std.mem.readInt(i32, &code_buf, .little);
    return @intCast(std.math.clamp(code, 0, 255));
}

pub const PendingRequest = struct {
    handle: c.HANDLE,
    req: ClientRequest,
};

pub const PipeServer = struct {
    gpa: std.mem.Allocator,
    pipe_name: []u8,
    pipe_name_w: [:0]u16,
    wake: c.HANDLE,
    ready: c.HANDLE = null,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: c.HANDLE = null,
    lock: c.SRWLOCK = std.mem.zeroes(c.SRWLOCK),
    queue: std.ArrayList(PendingRequest) = .empty,

    pub fn start(gpa: std.mem.Allocator, raw_name: []const u8, wake: c.HANDLE) !*PipeServer {
        const s = try gpa.create(PipeServer);
        errdefer gpa.destroy(s);
        const norm = try normalizePipeName(gpa, raw_name);
        errdefer gpa.free(norm);
        const wname = try std.unicode.utf8ToUtf16LeAllocZ(gpa, norm);
        errdefer gpa.free(wname);
        const ready = c.CreateEventW(null, 1, 0, null);
        errdefer if (ready != null) {
            _ = c.CloseHandle(ready);
        };
        s.* = .{
            .gpa = gpa,
            .pipe_name = norm,
            .pipe_name_w = wname,
            .wake = wake,
            .ready = ready,
        };
        const th = c.CreateThread(null, 0, acceptLoop, s, 0, null);
        if (th == null) return error.ThreadFailed;
        s.thread = th;
        if (ready != null) _ = c.WaitForSingleObject(ready, 2000);
        return s;
    }

    pub fn popPending(s: *PipeServer) ?PendingRequest {
        c.AcquireSRWLockExclusive(&s.lock);
        defer c.ReleaseSRWLockExclusive(&s.lock);
        if (s.queue.items.len == 0) return null;
        return s.queue.orderedRemove(0);
    }

    pub fn deinit(s: *PipeServer) void {
        s.stopping.store(true, .release);
        // Unblock ConnectNamedPipe by making one dummy client connection.
        const dummy = c.CreateFileW(
            s.pipe_name_w.ptr,
            c.GENERIC_READ | c.GENERIC_WRITE,
            0,
            null,
            c.OPEN_EXISTING,
            0,
            null,
        );
        if (dummy != c.INVALID_HANDLE_VALUE and dummy != null) {
            _ = c.CloseHandle(dummy);
        }
        if (s.thread != null) {
            _ = c.WaitForSingleObject(s.thread, 3000);
            _ = c.CloseHandle(s.thread);
            s.thread = null;
        }
        if (s.ready != null) {
            _ = c.CloseHandle(s.ready);
            s.ready = null;
        }
        c.AcquireSRWLockExclusive(&s.lock);
        for (s.queue.items) |*item| {
            item.req.deinit(s.gpa);
            closeServerPipe(item.handle);
        }
        s.queue.deinit(s.gpa);
        c.ReleaseSRWLockExclusive(&s.lock);
        s.gpa.free(s.pipe_name_w);
        s.gpa.free(s.pipe_name);
        s.gpa.destroy(s);
    }

    fn acceptLoop(arg: ?*anyopaque) callconv(.c) c.DWORD {
        const s: *PipeServer = @ptrCast(@alignCast(arg.?));
        while (!s.stopping.load(.acquire)) {
            const h = c.CreateNamedPipeW(
                s.pipe_name_w.ptr,
                c.PIPE_ACCESS_DUPLEX,
                c.PIPE_TYPE_BYTE | c.PIPE_READMODE_BYTE | c.PIPE_WAIT,
                c.PIPE_UNLIMITED_INSTANCES,
                65536,
                65536,
                0,
                null,
            );
            if (h == c.INVALID_HANDLE_VALUE or h == null) {
                c.Sleep(20);
                continue;
            }
            if (s.ready != null) _ = c.SetEvent(s.ready);
            const ok = c.ConnectNamedPipe(h, null);
            if (ok == 0 and c.GetLastError() != c.ERROR_PIPE_CONNECTED) {
                _ = c.CloseHandle(h);
                continue;
            }
            if (s.stopping.load(.acquire)) {
                closeServerPipe(h);
                break;
            }
            const req = recvRequest(s.gpa, h) catch {
                closeServerPipe(h);
                continue;
            };
            c.AcquireSRWLockExclusive(&s.lock);
            s.queue.append(s.gpa, .{ .handle = h, .req = req }) catch {
                var r = req;
                r.deinit(s.gpa);
                closeServerPipe(h);
                c.ReleaseSRWLockExclusive(&s.lock);
                continue;
            };
            c.ReleaseSRWLockExclusive(&s.lock);
            if (s.wake != null) _ = c.SetEvent(s.wake);
        }
        return 0;
    }
};

test "isValidSessionName and normalizePipeName" {
    const gpa = std.testing.allocator;
    try std.testing.expect(isValidSessionName("work"));
    try std.testing.expect(!isValidSessionName(""));
    try std.testing.expect(!isValidSessionName("has space"));

    const p1 = try normalizePipeName(gpa, "zterm-test");
    defer gpa.free(p1);
    try std.testing.expectEqualStrings("\\\\.\\pipe\\zterm-test", p1);

    const p2 = try normalizePipeName(gpa, "\\\\.\\pipe\\custom");
    defer gpa.free(p2);
    try std.testing.expectEqualStrings("\\\\.\\pipe\\custom", p2);
}

test "Named Pipe server round-trips msg, spawn, and attach" {
    const gpa = std.testing.allocator;
    const pname = try std.fmt.allocPrint(gpa, "\\\\.\\pipe\\zterm-unit-{d}", .{c.GetCurrentProcessId()});
    defer gpa.free(pname);

    const wake = c.CreateEventW(null, 0, 0, null);
    defer _ = c.CloseHandle(wake);

    const srv = try PipeServer.start(gpa, pname, wake);
    defer srv.deinit();

    // 1. msg round-trip
    const MsgThread = struct {
        pipe: []const u8,
        ok: bool = false,
        fn run(arg: ?*anyopaque) callconv(.c) c.DWORD {
            const ctx: *@This() = @ptrCast(@alignCast(arg.?));
            const rep = runMsg(std.heap.smp_allocator, ctx.pipe, &.{ "ping", "abc" }) catch return 1;
            defer std.heap.smp_allocator.free(rep.body);
            ctx.ok = rep.ok and std.mem.eql(u8, rep.body, "pong");
            return 0;
        }
    };
    var mctx: MsgThread = .{ .pipe = pname };
    const mth = c.CreateThread(null, 0, MsgThread.run, &mctx, 0, null).?;
    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(wake, 10000));
    var req1 = srv.popPending().?;
    defer req1.req.deinit(gpa);
    try std.testing.expectEqualStrings("ping", req1.req.msg.argv[0]);
    try std.testing.expectEqualStrings("abc", req1.req.msg.argv[1]);
    sendMsgReply(req1.handle, true, "pong");
    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(mth, 10000));
    _ = c.CloseHandle(mth);
    try std.testing.expect(mctx.ok);

    // 2. spawn with profile round-trip
    const SpawnThread = struct {
        pipe: []const u8,
        code: u8 = 255,
        fn run(arg: ?*anyopaque) callconv(.c) c.DWORD {
            const ctx: *@This() = @ptrCast(@alignCast(arg.?));
            var env = std.process.Environ.Map.init(std.heap.smp_allocator);
            defer env.deinit();
            env.put("ZTERM_TEST_ENV", "42") catch return 1;
            ctx.code = runClientWithOptions(std.heap.smp_allocator, ctx.pipe, "dev", "C:\\work", &.{ "cmd.exe" }, &env) catch return 2;
            return 0;
        }
    };
    var sctx: SpawnThread = .{ .pipe = pname };
    const sth = c.CreateThread(null, 0, SpawnThread.run, &sctx, 0, null).?;
    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(wake, 10000));
    var req2 = srv.popPending().?;
    defer req2.req.deinit(gpa);
    try std.testing.expectEqualStrings("dev", req2.req.spawn.profile.?);
    try std.testing.expectEqualStrings("C:\\work", req2.req.spawn.cwd.?);
    try std.testing.expectEqualStrings("cmd.exe", req2.req.spawn.argv[0]);
    try std.testing.expectEqual(@as(usize, 1), req2.req.spawn.env.len);
    sendExit(req2.handle, 7);
    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(sth, 10000));
    _ = c.CloseHandle(sth);
    try std.testing.expectEqual(@as(u8, 7), sctx.code);

    // 3. attach round-trip
    const AttachThread = struct {
        pipe: []const u8,
        code: u8 = 255,
        fn run(arg: ?*anyopaque) callconv(.c) c.DWORD {
            const ctx: *@This() = @ptrCast(@alignCast(arg.?));
            var env = std.process.Environ.Map.init(std.heap.smp_allocator);
            defer env.deinit();
            ctx.code = runAttachClientWithCwd(std.heap.smp_allocator, ctx.pipe, "main", "C:\\proj", &.{}, &env) catch return 2;
            return 0;
        }
    };
    var actx: AttachThread = .{ .pipe = pname };
    const ath = c.CreateThread(null, 0, AttachThread.run, &actx, 0, null).?;
    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(wake, 10000));
    var req3 = srv.popPending().?;
    defer req3.req.deinit(gpa);
    try std.testing.expectEqualStrings("main", req3.req.attach.name);
    try std.testing.expectEqualStrings("C:\\proj", req3.req.attach.cwd.?);
    sendExit(req3.handle, 0);
    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(ath, 10000));
    _ = c.CloseHandle(ath);
    try std.testing.expectEqual(@as(u8, 0), actx.code);
}

test "fuzz recvRequest on truncated, malformed, and oversized pipe frames" {
    const gpa = std.testing.allocator;
    const feedFrame = struct {
        fn run(allocator: std.mem.Allocator, data: []const u8) void {
            var rh: c.HANDLE = null;
            var wh: c.HANDLE = null;
            if (c.CreatePipe(&rh, &wh, null, @intCast(@max(data.len + 16, 1024))) == 0) return;
            if (data.len > 0) writeAllHandle(wh, data) catch {};
            _ = c.CloseHandle(wh);
            defer _ = c.CloseHandle(rh);
            if (recvRequest(allocator, rh)) |req_val| {
                var req = req_val;
                req.deinit(allocator);
            } else |_| {}
        }
    }.run;

    const u32le = struct {
        fn f(v: u32) [4]u8 {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .little);
            return b;
        }
    }.f;

    // Deterministic malformed/boundary frames
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(gpa);
    const magics = [_]u32{ msg_magic, attach_magic, spawn_profile_magic, 0, 1, 0xffffffff };
    for (magics) |m| {
        // Empty after magic
        feedFrame(gpa, &u32le(m));
        // Oversized counts / lengths
        for ([_]u32{ 0, 1, 1025, 4097, 0xffffffff }) |cnt| {
            frame.clearRetainingCapacity();
            try frame.appendSlice(gpa, &u32le(m));
            try frame.appendSlice(gpa, &u32le(cnt));
            feedFrame(gpa, frame.items);

            frame.clearRetainingCapacity();
            try frame.appendSlice(gpa, &u32le(m));
            try frame.appendSlice(gpa, &u32le(1));
            try frame.appendSlice(gpa, &u32le(cnt));
            try frame.appendSlice(gpa, &u32le(cnt));
            try frame.appendSlice(gpa, &u32le(0xffffffff));
            feedFrame(gpa, frame.items);
        }
    }

    // Valid msg frame truncated at every byte boundary
    frame.clearRetainingCapacity();
    try frame.appendSlice(gpa, &u32le(msg_magic));
    try frame.appendSlice(gpa, &u32le(2));
    try frame.appendSlice(gpa, &u32le(4));
    try frame.appendSlice(gpa, "ping");
    try frame.appendSlice(gpa, &u32le(3));
    try frame.appendSlice(gpa, "abc");
    for (0..frame.items.len + 1) |cut| {
        feedFrame(gpa, frame.items[0..cut]);
    }

    // Valid attach frame truncated at every byte boundary
    frame.clearRetainingCapacity();
    try frame.appendSlice(gpa, &u32le(attach_magic));
    try frame.appendSlice(gpa, &u32le(4));
    try frame.appendSlice(gpa, "main");
    try frame.appendSlice(gpa, &u32le(1));
    try frame.appendSlice(gpa, &u32le(1));
    try frame.appendSlice(gpa, &u32le(1));
    try frame.appendSlice(gpa, &u32le(3));
    try frame.appendSlice(gpa, "cwd");
    try frame.appendSlice(gpa, &u32le(3));
    try frame.appendSlice(gpa, "cmd");
    try frame.appendSlice(gpa, &u32le(3));
    try frame.appendSlice(gpa, "A=B");
    for (0..frame.items.len + 1) |cut| {
        feedFrame(gpa, frame.items[0..cut]);
    }

    // Valid spawn_profile frame truncated at every byte boundary
    frame.clearRetainingCapacity();
    try frame.appendSlice(gpa, &u32le(spawn_profile_magic));
    try frame.appendSlice(gpa, &u32le(3));
    try frame.appendSlice(gpa, "dev");
    try frame.appendSlice(gpa, &u32le(1));
    try frame.appendSlice(gpa, &u32le(1));
    try frame.appendSlice(gpa, &u32le(0));
    try frame.appendSlice(gpa, &u32le(2));
    try frame.appendSlice(gpa, "C:");
    try frame.appendSlice(gpa, &u32le(2));
    try frame.appendSlice(gpa, "sh");
    for (0..frame.items.len + 1) |cut| {
        feedFrame(gpa, frame.items[0..cut]);
    }

    // 250 PRNG-fuzzed frames (mix of magic prefixes + random payloads)
    var prng = std.Random.DefaultPrng.init(0x5a54_4d31_f022);
    const rng = prng.random();
    var buf: [256]u8 = undefined;
    for (0..250) |i| {
        const len = rng.intRangeAtMost(usize, 0, buf.len);
        rng.bytes(buf[0..len]);
        if (len >= 4 and i % 2 == 0) {
            const m = magics[rng.uintLessThan(usize, magics.len)];
            buf[0..4].* = u32le(m);
        }
        feedFrame(gpa, buf[0..len]);
    }
}
