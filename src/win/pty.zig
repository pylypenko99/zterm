//! ConPTY session: child process, reader thread and a non-blocking writer.
const std = @import("std");
const c = @import("c");

/// Joins arguments the way Windows programs split them again.
pub fn commandLine(gpa: std.mem.Allocator, argv: []const []const u8) ![:0]u16 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (argv, 0..) |s, n| {
        if (n > 0) try out.append(gpa, ' ');
        if (s.len > 0 and std.mem.findAny(u8, s, " \t\"") == null) {
            try out.appendSlice(gpa, s);
            continue;
        }
        try out.append(gpa, '"');
        var slashes: usize = 0;
        for (s) |b| {
            if (b == '"') try out.appendNTimes(gpa, '\\', slashes + 1);
            slashes = if (b == '\\') slashes + 1 else 0;
            try out.append(gpa, b);
        }
        try out.appendNTimes(gpa, '\\', slashes);
        try out.append(gpa, '"');
    }
    return std.unicode.utf8ToUtf16LeAllocZ(gpa, out.items);
}

fn asciiLessInsensitive(_: void, a: [2][]const u8, b: [2][]const u8) bool {
    const n = @min(a[0].len, b[0].len);
    for (0..n) |i| {
        const ca = std.ascii.toLower(a[0][i]);
        const cb = std.ascii.toLower(b[0][i]);
        if (ca != cb) return ca < cb;
    }
    return a[0].len < b[0].len;
}

fn eqInsensitive(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn buildEnvBlock(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, extra: []const [2][]const u8) ![]u16 {
    var entries: std.ArrayList([2][]const u8) = .empty;
    defer entries.deinit(gpa);

    for (env.keys(), env.values()) |k, v| {
        var overridden = false;
        for (extra) |ex| {
            if (eqInsensitive(k, ex[0])) {
                overridden = true;
                break;
            }
        }
        if (!overridden) try entries.append(gpa, .{ k, v });
    }
    for (extra) |ex| {
        var replaced = false;
        for (entries.items) |*item| {
            if (eqInsensitive(item[0], ex[0])) {
                item.* = ex;
                replaced = true;
                break;
            }
        }
        if (!replaced) try entries.append(gpa, ex);
    }
    std.mem.sort([2][]const u8, entries.items, {}, asciiLessInsensitive);

    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(gpa);
    for (entries.items) |kv| {
        const k16 = try std.unicode.utf8ToUtf16LeAlloc(gpa, kv[0]);
        defer gpa.free(k16);
        const v16 = try std.unicode.utf8ToUtf16LeAlloc(gpa, kv[1]);
        defer gpa.free(v16);
        try out.appendSlice(gpa, k16);
        try out.append(gpa, '=');
        try out.appendSlice(gpa, v16);
        try out.append(gpa, 0);
    }
    try out.append(gpa, 0);
    return out.toOwnedSlice(gpa);
}

pub const Pty = struct {
    gpa: std.mem.Allocator,
    console: c.HPCON = null,
    /// Our ends of the pipes.
    input: c.HANDLE = null,
    output: c.HANDLE = null,
    process: c.HANDLE = null,
    writer_thread: c.HANDLE = null,
    stopping: std.atomic.Value(bool) = .init(false),
    lock: c.SRWLOCK = std.mem.zeroes(c.SRWLOCK),
    ready: c.CONDITION_VARIABLE = std.mem.zeroes(c.CONDITION_VARIABLE),
    queue: std.ArrayList(u8) = .empty,

    /// The child inherits the environment of this process.
    pub fn spawn(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, argv: []const []const u8, cwd: ?[]const u8, cols: usize, lines: usize) !Pty {
        return spawnWithEnv(gpa, env, &.{}, argv, cwd, cols, lines);
    }

    pub fn spawnWithEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, extra_env: []const [2][]const u8, argv: []const []const u8, cwd: ?[]const u8, cols: usize, lines: usize) !Pty {
        const command = try commandLine(gpa, argv);
        defer gpa.free(command);
        const dir: ?[:0]u16 = if (cwd) |d| try std.unicode.utf8ToUtf16LeAllocZ(gpa, d) else null;
        defer if (dir) |d| gpa.free(d);
        const env_block: ?[]u16 = if (extra_env.len > 0) try buildEnvBlock(gpa, env, extra_env) else null;
        defer if (env_block) |eb| gpa.free(eb);

        var p: Pty = .{ .gpa = gpa };
        var child_in: c.HANDLE = null;
        var child_out: c.HANDLE = null;
        if (c.CreatePipe(&child_in, &p.input, null, 0) == 0) return error.Pipe;
        errdefer if (p.input != null) {
            _ = c.CloseHandle(p.input);
            p.input = null;
        };
        if (c.CreatePipe(&p.output, &child_out, null, 1 << 20) == 0) {
            _ = c.CloseHandle(child_in);
            return error.Pipe;
        }
        errdefer if (p.output != null) {
            _ = c.CloseHandle(p.output);
            p.output = null;
        };
        const hr = c.CreatePseudoConsole(coord(cols, lines), child_in, child_out, 0, &p.console);
        _ = c.CloseHandle(child_in);
        _ = c.CloseHandle(child_out);
        if (hr < 0) return error.PseudoConsole;
        errdefer if (p.console != null) {
            c.ClosePseudoConsole(p.console);
            p.console = null;
        };

        var size: c.SIZE_T = 0;
        _ = c.InitializeProcThreadAttributeList(null, 1, 0, &size);
        const buf = try gpa.alignedAlloc(u8, .@"16", size);
        defer gpa.free(buf);
        var si = std.mem.zeroes(c.STARTUPINFOEXW);
        si.StartupInfo.cb = @sizeOf(c.STARTUPINFOEXW);
        // Null standard handles stop the child from using redirected handles of ours.
        si.StartupInfo.dwFlags = c.STARTF_USESTDHANDLES;
        si.lpAttributeList = @ptrCast(buf.ptr);
        if (c.InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size) == 0) return error.Attributes;
        defer c.DeleteProcThreadAttributeList(si.lpAttributeList);
        const attribute_pseudoconsole = 0x20016;
        if (c.UpdateProcThreadAttribute(si.lpAttributeList, 0, attribute_pseudoconsole, p.console, @sizeOf(c.HPCON), null, null) == 0) return error.Attributes;

        var pi = std.mem.zeroes(c.PROCESS_INFORMATION);
        const flags = c.EXTENDED_STARTUPINFO_PRESENT | c.CREATE_UNICODE_ENVIRONMENT;
        const env_ptr: ?*anyopaque = if (env_block) |eb| @ptrCast(eb.ptr) else null;
        if (c.CreateProcessW(null, command.ptr, null, null, 0, flags, env_ptr, if (dir) |d| d.ptr else null, &si.StartupInfo, &pi) == 0) return error.CreateProcess;
        _ = c.CloseHandle(pi.hThread);
        p.process = pi.hProcess;
        return p;
    }

    /// Starts the writer. The Pty must stay at a stable address from here on.
    pub fn start(p: *Pty) !void {
        const h = c.CreateThread(null, 0, writer, p, 0, null);
        if (h == null) return error.Thread;
        p.writer_thread = h;
    }

    /// Returns true once the child process has terminated.
    pub fn exited(p: *const Pty) bool {
        return p.process != null and c.WaitForSingleObject(p.process, 0) == c.WAIT_OBJECT_0;
    }

    /// Stops writer activity and closes the ConPTY host so a blocked reader sees EOF.
    pub fn shutdown(p: *Pty) void {
        p.stopping.store(true, .release);
        c.WakeConditionVariable(&p.ready);
        if (p.console != null) {
            c.ClosePseudoConsole(p.console);
            p.console = null;
        }
    }

    pub fn close(p: *Pty) void {
        p.shutdown();
        if (p.input != null) {
            _ = c.CloseHandle(p.input);
            p.input = null;
        }
        if (p.output != null) {
            _ = c.CloseHandle(p.output);
            p.output = null;
        }
        if (p.writer_thread != null) {
            _ = c.WaitForSingleObject(p.writer_thread, 1000);
            _ = c.CloseHandle(p.writer_thread);
            p.writer_thread = null;
        }
        if (p.process != null) {
            _ = c.CloseHandle(p.process);
            p.process = null;
        }
        p.queue.deinit(p.gpa);
    }

    fn coord(cols: usize, lines: usize) c.COORD {
        return .{ .X = @intCast(@min(cols, 32767)), .Y = @intCast(@min(lines, 32767)) };
    }

    pub fn resize(p: *Pty, cols: usize, lines: usize) void {
        if (p.console != null) _ = c.ResizePseudoConsole(p.console, coord(cols, lines));
    }

    pub fn read(p: *Pty, buf: []u8) ?[]u8 {
        var n: c.DWORD = 0;
        if (p.output == null or c.ReadFile(p.output, buf.ptr, @intCast(buf.len), &n, null) == 0 or n == 0) return null;
        return buf[0..n];
    }

    /// Queues bytes for the child. Never blocks on the pipe, so a big paste cannot freeze the UI.
    pub fn write(p: *Pty, bytes: []const u8) void {
        if (bytes.len == 0 or p.stopping.load(.acquire)) return;
        c.AcquireSRWLockExclusive(&p.lock);
        p.queue.appendSlice(p.gpa, bytes) catch {};
        c.ReleaseSRWLockExclusive(&p.lock);
        c.WakeConditionVariable(&p.ready);
    }

    fn writer(arg: ?*anyopaque) callconv(.c) c.DWORD {
        const p: *Pty = @ptrCast(@alignCast(arg.?));
        var batch: std.ArrayList(u8) = .empty;
        defer batch.deinit(p.gpa);
        while (true) {
            c.AcquireSRWLockExclusive(&p.lock);
            while (p.queue.items.len == 0 and !p.stopping.load(.acquire)) {
                _ = c.SleepConditionVariableSRW(&p.ready, &p.lock, c.INFINITE, 0);
            }
            if (p.queue.items.len == 0 and p.stopping.load(.acquire)) {
                c.ReleaseSRWLockExclusive(&p.lock);
                return 0;
            }
            std.mem.swap(std.ArrayList(u8), &batch, &p.queue);
            c.ReleaseSRWLockExclusive(&p.lock);
            var rest: []const u8 = batch.items;
            while (rest.len > 0) {
                if (p.input == null) return 0;
                var n: c.DWORD = 0;
                if (c.WriteFile(p.input, rest.ptr, @intCast(@min(rest.len, 1 << 16)), &n, null) == 0) return 0;
                rest = rest[n..];
            }
            batch.clearRetainingCapacity();
        }
    }
};

test "commandLine quotes spaces and embedded quotes" {
    const cmd = try commandLine(std.testing.allocator, &.{ "cmd.exe", "/c", "echo hi", "a\"b" });
    defer std.testing.allocator.free(cmd);
    const expected = std.unicode.utf8ToUtf16LeStringLiteral("cmd.exe /c \"echo hi\" \"a\\\"b\"");
    try std.testing.expectEqualSlices(u16, expected, cmd);
}

test "Pty.exited detects child termination and shutdown unblocks reader" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var pty = try Pty.spawn(std.testing.allocator, &env, &.{ "cmd.exe", "/c", "echo", "zterm-pty-test" }, null, 80, 24);
    errdefer pty.close();
    try pty.start();

    const Reader = struct {
        fn run(arg: ?*anyopaque) callconv(.c) c.DWORD {
            const p: *Pty = @ptrCast(@alignCast(arg.?));
            var buf: [4096]u8 = undefined;
            while (p.read(&buf)) |_| {}
            return 0;
        }
    };
    const th = c.CreateThread(null, 0, Reader.run, &pty, 0, null);
    try std.testing.expect(th != null);
    defer _ = c.CloseHandle(th);

    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(pty.process, 5000));
    try std.testing.expect(pty.exited());

    pty.shutdown();
    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(th, 2000));

    pty.close();
    try std.testing.expect(!pty.exited());
}
