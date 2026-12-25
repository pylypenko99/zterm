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

pub const Pty = struct {
    gpa: std.mem.Allocator,
    console: c.HPCON = null,
    /// Our ends of the pipes.
    input: c.HANDLE = null,
    output: c.HANDLE = null,
    process: c.HANDLE = null,
    lock: c.SRWLOCK = std.mem.zeroes(c.SRWLOCK),
    ready: c.CONDITION_VARIABLE = std.mem.zeroes(c.CONDITION_VARIABLE),
    queue: std.ArrayList(u8) = .empty,

    /// The child inherits the environment of this process, so `env` is not needed here.
    pub fn spawn(gpa: std.mem.Allocator, _: *const std.process.Environ.Map, argv: []const []const u8, cwd: ?[]const u8, cols: usize, lines: usize) !Pty {
        const command = try commandLine(gpa, argv);
        defer gpa.free(command);
        const dir: ?[:0]u16 = if (cwd) |d| try std.unicode.utf8ToUtf16LeAllocZ(gpa, d) else null;
        defer if (dir) |d| gpa.free(d);
        var p: Pty = .{ .gpa = gpa };
        var child_in: c.HANDLE = null;
        var child_out: c.HANDLE = null;
        if (c.CreatePipe(&child_in, &p.input, null, 0) == 0) return error.Pipe;
        if (c.CreatePipe(&p.output, &child_out, null, 1 << 20) == 0) return error.Pipe;
        const hr = c.CreatePseudoConsole(coord(cols, lines), child_in, child_out, 0, &p.console);
        _ = c.CloseHandle(child_in);
        _ = c.CloseHandle(child_out);
        if (hr < 0) return error.PseudoConsole;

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
        if (c.CreateProcessW(null, command.ptr, null, null, 0, flags, null, if (dir) |d| d.ptr else null, &si.StartupInfo, &pi) == 0) return error.CreateProcess;
        _ = c.CloseHandle(pi.hThread);
        p.process = pi.hProcess;
        return p;
    }

    /// Starts the writer. The Pty must stay at a stable address from here on.
    pub fn start(p: *Pty) !void {
        const h = c.CreateThread(null, 0, writer, p, 0, null);
        if (h == null) return error.Thread;
        _ = c.CloseHandle(h);
    }

    fn coord(cols: usize, lines: usize) c.COORD {
        return .{ .X = @intCast(@min(cols, 32767)), .Y = @intCast(@min(lines, 32767)) };
    }

    pub fn resize(p: *Pty, cols: usize, lines: usize) void {
        _ = c.ResizePseudoConsole(p.console, coord(cols, lines));
    }

    pub fn read(p: *Pty, buf: []u8) ?[]u8 {
        var n: c.DWORD = 0;
        if (c.ReadFile(p.output, buf.ptr, @intCast(buf.len), &n, null) == 0 or n == 0) return null;
        return buf[0..n];
    }

    /// Queues bytes for the child. Never blocks on the pipe, so a big paste cannot freeze the UI.
    pub fn write(p: *Pty, bytes: []const u8) void {
        if (bytes.len == 0) return;
        c.AcquireSRWLockExclusive(&p.lock);
        p.queue.appendSlice(p.gpa, bytes) catch {};
        c.ReleaseSRWLockExclusive(&p.lock);
        c.WakeConditionVariable(&p.ready);
    }

    fn writer(arg: ?*anyopaque) callconv(.c) c.DWORD {
        const p: *Pty = @ptrCast(@alignCast(arg.?));
        var batch: std.ArrayList(u8) = .empty;
        while (true) {
            c.AcquireSRWLockExclusive(&p.lock);
            while (p.queue.items.len == 0) _ = c.SleepConditionVariableSRW(&p.ready, &p.lock, c.INFINITE, 0);
            std.mem.swap(std.ArrayList(u8), &batch, &p.queue);
            c.ReleaseSRWLockExclusive(&p.lock);
            var rest: []const u8 = batch.items;
            while (rest.len > 0) {
                var n: c.DWORD = 0;
                if (c.WriteFile(p.input, rest.ptr, @intCast(@min(rest.len, 1 << 16)), &n, null) == 0) return 0;
                rest = rest[n..];
            }
            batch.clearRetainingCapacity();
        }
    }
};
