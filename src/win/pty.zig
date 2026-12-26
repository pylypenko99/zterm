//! ConPTY session supporting OpenConsole (`conpty.dll` + `OpenConsole.exe`)
//! with automatic fallback to inbox `kernel32.dll` ConHost.
const std = @import("std");
const c = @import("c");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Backend = enum { openconsole, conhost };

pub const CreatePseudoConsoleFn = *const fn (c.COORD, c.HANDLE, c.HANDLE, c.DWORD, *c.HPCON) callconv(.winapi) c.HRESULT;
pub const ResizePseudoConsoleFn = *const fn (c.HPCON, c.COORD) callconv(.winapi) c.HRESULT;
pub const ClosePseudoConsoleFn = *const fn (c.HPCON) callconv(.winapi) void;

pub const ConptyApi = struct {
    backend: Backend,
    dll: c.HMODULE = null,
    create: CreatePseudoConsoleFn,
    resize: ResizePseudoConsoleFn,
    close: ClosePseudoConsoleFn,
};

var cached_lock: c.SRWLOCK = std.mem.zeroes(c.SRWLOCK);
var cached_api: ?ConptyApi = null;

fn fileExistsW(path: [*:0]const u16) bool {
    const attr = c.GetFileAttributesW(path);
    return attr != c.INVALID_FILE_ATTRIBUTES and (attr & c.FILE_ATTRIBUTE_DIRECTORY) == 0;
}

fn dirExistsW(path: [*:0]const u16) bool {
    const attr = c.GetFileAttributesW(path);
    return attr != c.INVALID_FILE_ATTRIBUTES and (attr & c.FILE_ATTRIBUTE_DIRECTORY) != 0;
}

fn inboxApi() ConptyApi {
    return .{
        .backend = .conhost,
        .dll = null,
        .create = &c.CreatePseudoConsole,
        .resize = &c.ResizePseudoConsole,
        .close = &c.ClosePseudoConsole,
    };
}

fn loadConptyDll(gpa: std.mem.Allocator, dll_path_utf8: []const u8) !ConptyApi {
    const dll_w = try std.unicode.utf8ToUtf16LeAllocZ(gpa, dll_path_utf8);
    defer gpa.free(dll_w);
    return loadConptyDllW(dll_w.ptr);
}

fn loadConptyDllW(dll_w: [*:0]const u16) !ConptyApi {
    const dll = c.LoadLibraryExW(dll_w, null, c.LOAD_WITH_ALTERED_SEARCH_PATH) orelse return error.LoadConptyFailed;
    errdefer _ = c.FreeLibrary(dll);
    const p_create = c.GetProcAddress(dll, "CreatePseudoConsole") orelse return error.MissingConptyExport;
    const p_resize = c.GetProcAddress(dll, "ResizePseudoConsole") orelse return error.MissingConptyExport;
    const p_close = c.GetProcAddress(dll, "ClosePseudoConsole") orelse return error.MissingConptyExport;
    return .{
        .backend = .openconsole,
        .dll = dll,
        .create = @ptrCast(p_create),
        .resize = @ptrCast(p_resize),
        .close = @ptrCast(p_close),
    };
}

fn dirOfW(path: []const u16) []const u16 {
    var i: usize = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '\\' or path[i - 1] == '/') return path[0 .. i - 1];
    }
    return &.{};
}

fn joinW(gpa: std.mem.Allocator, dir: []const u16, leaf: []const u16) ![:0]u16 {
    const out = try gpa.allocSentinel(u16, dir.len + 1 + leaf.len, 0);
    @memcpy(out[0..dir.len], dir);
    out[dir.len] = '\\';
    @memcpy(out[dir.len + 1 ..], leaf);
    return out;
}

fn tryOpenConsoleInDir(gpa: std.mem.Allocator, dir: []const u16, require_exe: bool) ?ConptyApi {
    if (dir.len == 0) return null;
    const dll_p = joinW(gpa, dir, L("conpty.dll")) catch return null;
    defer gpa.free(dll_p);
    if (!fileExistsW(dll_p.ptr)) return null;
    if (require_exe) {
        const exe_p = joinW(gpa, dir, L("OpenConsole.exe")) catch return null;
        defer gpa.free(exe_p);
        if (!fileExistsW(exe_p.ptr)) return null;
    }
    return loadConptyDllW(dll_p.ptr) catch null;
}

fn parseBackendEnv(env: *const std.process.Environ.Map) ?Backend {
    const val = env.get("ZTERM_CONPTY_BACKEND") orelse return null;
    if (std.ascii.eqlIgnoreCase(val, "conhost")) return .conhost;
    if (std.ascii.eqlIgnoreCase(val, "openconsole")) return .openconsole;
    return null;
}

fn discoverOpenConsole(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) !ConptyApi {
    // 1. Explicit override via ZTERM_CONPTY_DLL (directory or full DLL path).
    if (env.get("ZTERM_CONPTY_DLL")) |spec| {
        if (spec.len > 0) {
            const spec_w = try std.unicode.utf8ToUtf16LeAllocZ(gpa, spec);
            defer gpa.free(spec_w);
            if (dirExistsW(spec_w.ptr)) {
                if (tryOpenConsoleInDir(gpa, spec_w, false)) |api| return api;
                return error.OpenConsoleNotFound;
            }
            return try loadConptyDll(gpa, spec);
        }
    }

    // 2. Side-by-side next to zterm.exe (requires both conpty.dll and OpenConsole.exe).
    var buf: [32768]u16 = undefined;
    const mod_len = c.GetModuleFileNameW(null, &buf, buf.len);
    if (mod_len > 0 and mod_len < buf.len) {
        const exe_dir = dirOfW(buf[0..mod_len]);
        if (tryOpenConsoleInDir(gpa, exe_dir, true)) |api| return api;
    }

    // 3. Sibling conpty.dll next to OpenConsole.exe found on PATH.
    const found_len = c.SearchPathW(null, L("OpenConsole.exe"), null, buf.len, &buf, null);
    if (found_len > 0 and found_len < buf.len) {
        const oc_dir = dirOfW(buf[0..found_len]);
        if (tryOpenConsoleInDir(gpa, oc_dir, true)) |api| return api;
    }

    return error.OpenConsoleNotFound;
}

pub fn resolveApi(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, force_backend: ?Backend) !ConptyApi {
    const mode = force_backend orelse parseBackendEnv(env);
    if (mode) |m| {
        if (m == .conhost) return inboxApi();
        return discoverOpenConsole(gpa, env);
    }
    return discoverOpenConsole(gpa, env) catch inboxApi();
}

/// Returns the cached default ConPTY API (OpenConsole if available, otherwise inbox ConHost).
/// Cached DLL handles stay loaded for process lifetime so no HPCON outlives its module.
pub fn getDefaultApi(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) !ConptyApi {
    if (parseBackendEnv(env)) |m| {
        return resolveApi(gpa, env, m);
    }
    c.AcquireSRWLockExclusive(&cached_lock);
    defer c.ReleaseSRWLockExclusive(&cached_lock);
    if (cached_api) |api| return api;
    const resolved = try resolveApi(gpa, env, null);
    cached_api = resolved;
    return resolved;
}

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
    api: ConptyApi,
    backend: Backend,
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

    pub fn backendName(p: *const Pty) []const u8 {
        return switch (p.backend) {
            .openconsole => "openconsole",
            .conhost => "conhost",
        };
    }

    /// The child inherits the environment of this process.
    pub fn spawn(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, argv: []const []const u8, cwd: ?[]const u8, cols: usize, lines: usize) !Pty {
        return spawnWithEnv(gpa, env, &.{}, argv, cwd, cols, lines);
    }

    pub fn spawnWithEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, extra_env: []const [2][]const u8, argv: []const []const u8, cwd: ?[]const u8, cols: usize, lines: usize) !Pty {
        const api = try getDefaultApi(gpa, env);
        return spawnWithApi(gpa, api, env, extra_env, argv, cwd, cols, lines);
    }

    pub fn spawnWithBackend(gpa: std.mem.Allocator, backend: Backend, env: *const std.process.Environ.Map, extra_env: []const [2][]const u8, argv: []const []const u8, cwd: ?[]const u8, cols: usize, lines: usize) !Pty {
        const api = try resolveApi(gpa, env, backend);
        return spawnWithApi(gpa, api, env, extra_env, argv, cwd, cols, lines);
    }

    fn spawnWithApi(gpa: std.mem.Allocator, api: ConptyApi, env: *const std.process.Environ.Map, extra_env: []const [2][]const u8, argv: []const []const u8, cwd: ?[]const u8, cols: usize, lines: usize) !Pty {
        const command = try commandLine(gpa, argv);
        defer gpa.free(command);
        const dir: ?[:0]u16 = if (cwd) |d| try std.unicode.utf8ToUtf16LeAllocZ(gpa, d) else null;
        defer if (dir) |d| gpa.free(d);
        const env_block: ?[]u16 = if (extra_env.len > 0) try buildEnvBlock(gpa, env, extra_env) else null;
        defer if (env_block) |eb| gpa.free(eb);

        var p: Pty = .{ .gpa = gpa, .api = api, .backend = api.backend };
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
        const hr = p.api.create(coord(cols, lines), child_in, child_out, 0, &p.console);
        _ = c.CloseHandle(child_in);
        _ = c.CloseHandle(child_out);
        if (hr < 0) return error.PseudoConsole;
        errdefer if (p.console != null) {
            p.api.close(p.console);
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
            p.api.close(p.console);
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
        if (p.console != null) _ = p.api.resize(p.console, coord(cols, lines));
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

fn runPtyLifecycleTest(pty: *Pty) !void {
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
    const th = c.CreateThread(null, 0, Reader.run, pty, 0, null);
    try std.testing.expect(th != null);
    defer _ = c.CloseHandle(th);

    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(pty.process, 5000));
    try std.testing.expect(pty.exited());

    pty.shutdown();
    try std.testing.expectEqual(@as(c.DWORD, c.WAIT_OBJECT_0), c.WaitForSingleObject(th, 2000));

    pty.close();
    try std.testing.expect(!pty.exited());
}

test "Pty.exited detects child termination and shutdown unblocks reader (default/OpenConsole)" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var pty = try Pty.spawn(std.testing.allocator, &env, &.{ "cmd.exe", "/c", "echo", "zterm-pty-test" }, null, 80, 24);
    if (discoverOpenConsole(std.testing.allocator, &env)) |probe| {
        if (probe.dll != null) _ = c.FreeLibrary(probe.dll);
        try std.testing.expectEqual(Backend.openconsole, pty.backend);
    } else |_| {}
    try runPtyLifecycleTest(&pty);
}

test "Pty supports explicit conhost fallback" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var pty = try Pty.spawnWithBackend(std.testing.allocator, .conhost, &env, &.{}, &.{ "cmd.exe", "/c", "echo", "zterm-conhost-test" }, null, 80, 24);
    try std.testing.expectEqual(Backend.conhost, pty.backend);
    try std.testing.expectEqualStrings("conhost", pty.backendName());
    try runPtyLifecycleTest(&pty);
}
