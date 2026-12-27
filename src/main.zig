//! Win32 front end: window, multi-pane workspace, input, DnD, ConfigEditor, profiles, themes, and sessions.
//! Shared logic lives in `app`.
const std = @import("std");
const c = @import("c");
const appmod = @import("app");
const core = @import("core");
const rendermod = @import("render");
const Pty = @import("win/pty.zig").Pty;
const win_font = @import("win/font.zig");
const Font = win_font.Font;
const gpu_mod = @import("win/gpu.zig");
const Gpu = gpu_mod.Gpu;
const DrawImage = gpu_mod.DrawImage;
const shell_ui = @import("win/shell_ui.zig");
const win_server = @import("win/server.zig");
const Renderer = rendermod.RendererFor(Gpu, Font);
const commandLine = @import("win/pty.zig").commandLine;
const input = @import("input");
const config = @import("config");
const Config = config.Config;
const mux = appmod.mux;

const L = std.unicode.utf8ToUtf16LeStringLiteral;
extern "user32" fn LoadCursorW(?*anyopaque, usize) callconv(.winapi) c.HCURSOR;
extern "user32" fn LoadImageW(c.HINSTANCE, usize, c.UINT, c_int, c_int, c.UINT) callconv(.winapi) c.HICON;
extern "user32" fn SetLayeredWindowAttributes(c.HWND, c.COLORREF, c.BYTE, c.DWORD) callconv(.winapi) c.WINBOOL;
extern "advapi32" fn RegGetValueW(usize, [*:0]const u16, [*:0]const u16, c.DWORD, ?*c.DWORD, ?*anyopaque, ?*c.DWORD) callconv(.winapi) c.LONG;

const IMAGE_ICON: c.UINT = 1;
const LR_DEFAULTCOLOR: c.UINT = 0x0000;
const LR_DEFAULTSIZE: c.UINT = 0x0040;
const GWLP_USERDATA_IDX: c_int = -21;

fn fontOptions(cfg: Config) win_font.Options {
    return .{
        .antialias = switch (cfg.font_antialias) {
            .lcd => .lcd,
            .grayscale => .grayscale,
            .none => .none,
        },
        .hinting = switch (cfg.font_hinting) {
            .none => .none,
            .slight => .slight,
            .medium => .medium,
            .full => .full,
        },
        .thickness = cfg.font_thickness,
    };
}

fn fileExistsUtf8(gpa: std.mem.Allocator, path: []const u8) bool {
    const w = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch return false;
    defer gpa.free(w);
    const attr = c.GetFileAttributesW(w.ptr);
    return attr != c.INVALID_FILE_ATTRIBUTES and (attr & c.FILE_ATTRIBUTE_DIRECTORY) == 0;
}

fn exeDirUtf8(gpa: std.mem.Allocator) ?[]u8 {
    var buf: [32768]u16 = undefined;
    const n = c.GetModuleFileNameW(null, &buf, buf.len);
    if (n == 0 or n >= buf.len) return null;
    const full = std.unicode.utf16LeToUtf8Alloc(gpa, buf[0..n]) catch return null;
    defer gpa.free(full);
    const dir = std.fs.path.dirname(full) orelse return null;
    return gpa.dupe(u8, dir) catch null;
}

fn findShellIntegrationDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]u8 {
    if (env.get("ZTERM_RESOURCES_DIR")) |rd| if (rd.len > 0) {
        const dir = std.fmt.allocPrint(gpa, "{s}\\shell-integration", .{rd}) catch return null;
        const probe = std.fmt.allocPrint(gpa, "{s}\\zterm.ps1", .{dir}) catch {
            gpa.free(dir);
            return null;
        };
        defer gpa.free(probe);
        if (fileExistsUtf8(gpa, probe)) return dir;
        gpa.free(dir);
    };
    if (exeDirUtf8(gpa)) |ed| {
        defer gpa.free(ed);
        const rels = [_][]const u8{ "\\shell-integration", "\\..\\..\\extra\\shell-integration" };
        for (rels) |rel| {
            const dir = std.fmt.allocPrint(gpa, "{s}{s}", .{ ed, rel }) catch continue;
            const probe = std.fmt.allocPrint(gpa, "{s}\\zterm.ps1", .{dir}) catch {
                gpa.free(dir);
                continue;
            };
            defer gpa.free(probe);
            if (fileExistsUtf8(gpa, probe)) return dir;
            gpa.free(dir);
        }
    }
    if (env.get("APPDATA")) |ad| if (ad.len > 0) {
        const dir = std.fmt.allocPrint(gpa, "{s}\\zterm\\shell-integration", .{ad}) catch return null;
        const probe = std.fmt.allocPrint(gpa, "{s}\\zterm.ps1", .{dir}) catch {
            gpa.free(dir);
            return null;
        };
        defer gpa.free(probe);
        if (fileExistsUtf8(gpa, probe)) return dir;
        gpa.free(dir);
    };
    return null;
}

fn isPowerShellExe(path: []const u8) bool {
    var base = path;
    var i: usize = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '\\' or path[i - 1] == '/') {
            base = path[i..];
            break;
        }
    }
    return std.ascii.eqlIgnoreCase(base, "powershell.exe") or
        std.ascii.eqlIgnoreCase(base, "powershell") or
        std.ascii.eqlIgnoreCase(base, "pwsh.exe") or
        std.ascii.eqlIgnoreCase(base, "pwsh");
}

const usage_text =
    \\Usage: zterm [OPTIONS] [-- COMMAND...]
    \\       zterm msg [--socket=PIPE] <COMMAND> [ARGS...]
    \\       zterm init-config [--force] [--config=PATH]
    \\       zterm settings [--config=PATH]
    \\       zterm theme <list|install FILE [--name=NAME]|remove NAME>
    \\
    \\Options:
    \\  -h, --help                   Show this help message and exit
    \\  -v, --version                Print version and exit
    \\      --config=PATH            Use a specific configuration file
    \\      --config-editor          Open graphical config editor on launch
    \\      --check-config[=PATH]    Validate config and imports, then exit
    \\      --init-config[=PATH]     Generate full documented config file and exit
    \\      --force                  Overwrite existing file with init-config
    \\      --shell=PATH             Override default shell executable
    \\      --opacity=FLOAT          Background opacity (0.0..1.0)
    \\      --opacity-cells          Apply opacity to non-default cell backgrounds
    \\      --blur                   Enable Windows backdrop blur
    \\      --renderer=MODE          Renderer backend: opengl, vulkan, gpu, or auto (default: opengl)
    \\      --theme=THEME            Initial theme: dark, light, or auto
    \\  -d, --working-directory=DIR  Initial working directory
    \\  -W, --window-size-chars=CxL  Initial window size (e.g. 100x30)
    \\      --history=N              Scrollback history line count
    \\      --latency-log            Log key-to-screen latency samples to stderr
    \\      --restore-session[=PATH] Restore tabs/splits/cwds from session file
    \\      --session=PATH           Override session file path
    \\      --profile=NAME           Launch using named [profiles.NAME]
    \\      --list-profiles          List configured profiles and exit
    \\      --server[=PIPE]          Run as background Named Pipe daemon
    \\      --client[=PIPE]          Open a new window via running server
    \\      --attach=NAME            Attach to (or create) named persistent session
    \\      --session-name=NAME      Alias for --attach=NAME
    \\  -e, --                       Execute remaining arguments as command
    \\
;

fn parseSize(s: []const u8) ?[2]usize {
    const sep = std.mem.findAny(u8, s, "xX") orelse return null;
    const cols = std.fmt.parseInt(usize, s[0..sep], 10) catch return null;
    const lines = std.fmt.parseInt(usize, s[sep + 1 ..], 10) catch return null;
    return .{ @max(2, cols), @max(1, lines) };
}

fn writeConsole(is_err: bool, bytes: []const u8) void {
    if (bytes.len == 0) return;
    const std_id: c.DWORD = if (is_err) c.STD_ERROR_HANDLE else c.STD_OUTPUT_HANDLE;
    var h = c.GetStdHandle(std_id);
    if (h == null or h == c.INVALID_HANDLE_VALUE) {
        if (c.AttachConsole(0xFFFFFFFF) != 0) {
            h = c.GetStdHandle(std_id);
        }
    }
    if (h == null or h == c.INVALID_HANDLE_VALUE) return;
    var off: usize = 0;
    while (off < bytes.len) {
        var written: c.DWORD = 0;
        const chunk: c.DWORD = @intCast(@min(bytes.len - off, 65536));
        if (c.WriteFile(h, bytes[off..].ptr, chunk, &written, null) == 0 or written == 0) break;
        off += written;
    }
}

fn printInitConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, sys: config.System, target: ?[]const u8, force: bool) noreturn {
    const path = config.writeDefaultConfig(arena, sys, target, force) catch |err| {
        const msg = switch (err) {
            error.AlreadyExists => std.fmt.allocPrint(
                gpa,
                "zterm: config already exists: {s} (use --force to overwrite)\n",
                .{target orelse (config.userConfigPath(arena, sys) catch "zterm.toml")},
            ) catch "zterm: config already exists (use --force to overwrite)\n",
            else => std.fmt.allocPrint(gpa, "zterm: failed to write config: {t}\n", .{err}) catch "zterm: failed to write config\n",
        };
        writeConsole(true, msg);
        c.ExitProcess(1);
    };
    const msg = std.fmt.allocPrint(gpa, "Created config: {s}\n", .{path}) catch "Created config\n";
    writeConsole(false, msg);
    c.ExitProcess(0);
}

fn detectWindowsDarkTheme() bool {
    var value: c.DWORD = 1;
    var size: c.DWORD = @sizeOf(c.DWORD);
    const subkey = L("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize");
    const name = L("AppsUseLightTheme");
    const rc = RegGetValueW(0xFFFFFFFF80000001, subkey, name, c.RRF_RT_REG_DWORD, null, &value, &size);
    if (rc != 0) return true;
    return value == 0;
}

fn applyDwmDarkMode(hwnd: c.HWND, is_dark: bool) void {
    var dark: c.WINBOOL = if (is_dark) 1 else 0;
    _ = c.DwmSetWindowAttribute(hwnd, 20, &dark, @sizeOf(c.WINBOOL));
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn kittyFileLoader(_: ?*anyopaque, path: []const u8, is_temp: bool, gpa: std.mem.Allocator) ?[]u8 {
    if (path.len == 0 or path.len > 4096) return null;
    // Security: restrict reads to %TEMP% / %TMP% directories.
    var allowed = false;
    var tbuf: [1024]u16 = undefined;
    const tlen = c.GetTempPathW(tbuf.len, &tbuf);
    if (tlen > 0 and tlen < tbuf.len) {
        if (std.unicode.utf16LeToUtf8Alloc(gpa, tbuf[0..tlen]) catch null) |tdir| {
            defer gpa.free(tdir);
            if (startsWithIgnoreCase(path, tdir)) allowed = true;
        }
    }
    if (!allowed) {
        var norm_buf: [1024]u8 = undefined;
        if (path.len < norm_buf.len) {
            for (path, 0..) |b, i| norm_buf[i] = if (b == '/') '\\' else b;
            const norm = norm_buf[0..path.len];
            if (tlen > 0 and tlen < tbuf.len) {
                if (std.unicode.utf16LeToUtf8Alloc(gpa, tbuf[0..tlen]) catch null) |tdir| {
                    defer gpa.free(tdir);
                    if (startsWithIgnoreCase(norm, tdir)) allowed = true;
                }
            }
        }
    }
    if (!allowed) return null;

    const path_w = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch return null;
    defer gpa.free(path_w);
    const h = c.CreateFileW(path_w.ptr, c.GENERIC_READ, c.FILE_SHARE_READ, null, c.OPEN_EXISTING, c.FILE_ATTRIBUTE_NORMAL, null);
    if (h == c.INVALID_HANDLE_VALUE or h == null) return null;
    defer {
        _ = c.CloseHandle(h);
        if (is_temp and std.mem.find(u8, path, "tty-graphics-protocol") != null) {
            _ = c.DeleteFileW(path_w.ptr);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (out.items.len < core.graphics.max_total_bytes) {
        var got: c.DWORD = 0;
        if (c.ReadFile(h, &buf, buf.len, &got, null) == 0 or got == 0) break;
        out.appendSlice(gpa, buf[0..got]) catch {
            out.deinit(gpa);
            return null;
        };
    }
    return out.toOwnedSlice(gpa) catch {
        out.deinit(gpa);
        return null;
    };
}

const EditorSavedPane = struct {
    id: mux.PaneId,
    cfg: Config,
    font_size: f32,
    base_colors: core.palette.Palette,
    dark_palette: core.palette.Palette,
    light_palette: core.palette.Palette,
    is_dark: bool,
};

const Pane = struct {
    id: mux.PaneId,
    app: *App,
    state: appmod.State,
    pty: Pty,
    lock: c.SRWLOCK = std.mem.zeroes(c.SRWLOCK),
    ui_waiting: std.atomic.Value(bool) = .init(false),
    pty_closed: std.atomic.Value(bool) = .init(false),
    reader_thread: c.HANDLE = null,
    rect: mux.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    pad_x_eff: i32 = 0,
    pad_y_eff: i32 = 0,
    preview_saved_palette: ?core.palette.Palette = null,
    preview_saved_dark: bool = true,

    fn acquire(p: *Pane) void {
        p.ui_waiting.store(true, .release);
        c.AcquireSRWLockExclusive(&p.lock);
        p.ui_waiting.store(false, .release);
    }

    fn unlock(p: *Pane) void {
        c.ReleaseSRWLockExclusive(&p.lock);
    }

    fn reader(arg: ?*anyopaque) callconv(.c) c.DWORD {
        const p: *Pane = @ptrCast(@alignCast(arg.?));
        const gpa = p.app.gpa;
        const buf = gpa.alloc(u8, 64 << 10) catch {
            p.pty_closed.store(true, .release);
            _ = c.SetEvent(p.app.wake);
            return 1;
        };
        defer gpa.free(buf);
        while (p.pty.read(buf)) |data| {
            while (p.ui_waiting.load(.acquire)) std.atomic.spinLoopHint();
            c.AcquireSRWLockExclusive(&p.lock);
            p.state.feed(data);
            if (p.state.term.reply.items.len > 0) {
                p.pty.write(p.state.term.reply.items);
                p.state.term.reply.clearRetainingCapacity();
            }
            c.ReleaseSRWLockExclusive(&p.lock);
            if (!p.app.dirty.swap(true, .acq_rel)) {
                if (p.app.log_latency and p.app.last_input_qpc != 0) p.app.pty_dirty_seen = true;
                _ = c.SetEvent(p.app.wake);
            }
        }
        p.pty_closed.store(true, .release);
        _ = c.SetEvent(p.app.wake);
        return 0;
    }

    fn cellAt(p: *const Pane, font: *const Font, px: i32, py: i32) [2]usize {
        return appmod.cellAtPixel(
            px,
            py,
            p.rect.x,
            p.rect.y,
            p.pad_x_eff,
            p.pad_y_eff,
            font.cell_w,
            font.cell_h,
            p.state.term.main.cols,
            p.state.term.main.lines,
        );
    }

    fn updateGeom(p: *Pane, r: mux.Rect, font: *const Font) void {
        p.rect = r;
        const base_x = p.app.scaled(@max(0, p.state.cfg.pad_x));
        const base_y = p.app.scaled(@max(0, p.state.cfg.pad_y));
        const rw: u32 = @intCast(@max(1, r.w));
        const rh: u32 = @intCast(@max(1, r.h));
        const cols = @max(2, (rw -| @as(u32, @intCast(base_x * 2))) / font.cell_w);
        const lines = @max(1, (rh -| @as(u32, @intCast(base_y * 2))) / font.cell_h);
        p.acquire();
        p.state.term.cell_w = font.cell_w;
        p.state.term.cell_h = font.cell_h;
        p.state.term.win_w = rw;
        p.state.term.win_h = rh;
        p.state.term.graphics.cell_w = font.cell_w;
        p.state.term.graphics.cell_h = font.cell_h;
        const changed = p.state.resize(cols, lines) catch false;
        var reply_buf: [128]u8 = undefined;
        var reply_len: usize = 0;
        if (p.state.term.reply.items.len > 0) {
            reply_len = @min(reply_buf.len, p.state.term.reply.items.len);
            @memcpy(reply_buf[0..reply_len], p.state.term.reply.items[0..reply_len]);
            p.state.term.reply.clearRetainingCapacity();
        }
        const eff = appmod.contentPadding(
            r.w,
            r.h,
            p.state.term.main.cols,
            p.state.term.main.lines,
            font.cell_w,
            font.cell_h,
            base_x,
            base_y,
            p.state.cfg.dynamic_padding,
        );
        p.pad_x_eff = eff[0];
        p.pad_y_eff = eff[1];
        p.unlock();
        if (changed) p.pty.resize(cols, lines);
        if (reply_len > 0) p.pty.write(reply_buf[0..reply_len]);
    }

    fn destroy(p: *Pane) void {
        const gpa = p.app.gpa;
        p.pty.shutdown();
        if (p.reader_thread != null) {
            if (c.WaitForSingleObject(p.reader_thread, 1000) != c.WAIT_OBJECT_0) {
                _ = c.CancelSynchronousIo(p.reader_thread);
                _ = c.WaitForSingleObject(p.reader_thread, 500);
            }
            _ = c.CloseHandle(p.reader_thread);
            p.reader_thread = null;
        }
        p.pty.close();
        p.state.deinit();
        gpa.destroy(p);
    }
};

const App = struct {
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cfg: Config,
    cfg_arena: std.heap.ArenaAllocator,
    cfg_path: []const u8,
    cfg_imports: []const []const u8 = &.{},
    cfg_stamp: u64 = 0,
    sys: config.System,
    hwnd: c.HWND = null,
    host: ?*Host = null,
    client_pipe: ?c.HANDLE = null,
    session_name: ?[]u8 = null,
    listen_pipe: ?[]const u8 = null,
    icon_sm: c.HICON = null,
    taskbar: shell_ui.TaskbarProgress = .{},
    notifier: shell_ui.Notifier = .{},
    owns_com: bool = false,
    font: Font,
    font_size: f32 = 11.25,
    renderer: Renderer,
    workspace: mux.Workspace,
    panes: std.ArrayList(*Pane) = .empty,
    next_pane_id: mux.PaneId = 1,
    pane_rects: std.ArrayList(mux.PaneRect) = .empty,
    tab_infos: std.ArrayList(rendermod.TabInfo) = .empty,
    draw_images: std.ArrayList(DrawImage) = .empty,
    ime_preedit: std.ArrayList(u8) = .empty,
    drag_divider: ?mux.DividerHit = null,
    drag_tab: ?usize = null,
    drag_scrollbar_pane: ?mux.PaneId = null,
    last_tab_click_idx: ?usize = null,
    last_tab_click_ms: u32 = 0,
    pipe_seq: u64 = 0,
    broadcast_input: bool = false,
    runs_command: bool = false,
    session_path_override: ?[]const u8 = null,
    editor_saved_cfg: ?Config = null,
    editor_saved_font_size: f32 = 0,
    editor_saved_panes: std.ArrayList(EditorSavedPane) = .empty,
    editor_owned_font_family: ?[]u8 = null,
    editor_owned_title: ?[]u8 = null,
    bell_until_ms: u64 = 0,
    last_activity_ms: u64 = 0,
    mouse_hidden: bool = false,
    log_latency: bool = false,
    last_input_qpc: i64 = 0,
    qpc_freq: i64 = 0,
    pty_dirty_seen: bool = false,
    focused: bool = true,
    should_quit: bool = false,
    dirty: std.atomic.Value(bool) = .init(true),
    wake: c.HANDLE = null,
    dpi: u32 = 96,
    wheel: i32 = 0,
    high_surrogate: u16 = 0,
    restore: c.WINDOWPLACEMENT = std.mem.zeroes(c.WINDOWPLACEMENT),
    fullscreen: bool = false,

    fn scaled(a: *const App, px: i32) i32 {
        return @divTrunc(px * @as(i32, @intCast(a.dpi)), 96);
    }

    fn tabBarH(a: *const App) i32 {
        return switch (a.cfg.modules.mux.show_tab_bar) {
            .never => 0,
            .always, .auto => @intCast(a.font.cell_h + 6),
        };
    }

    fn splitGap(a: *const App) i32 {
        return @max(0, a.cfg.modules.mux.split_gap);
    }

    fn findPane(a: *App, id: mux.PaneId) ?*Pane {
        for (a.panes.items) |p| if (p.id == id) return p;
        return null;
    }

    fn activePane(a: *App) *Pane {
        return a.findPane(a.workspace.activePane()) orelse a.panes.items[0];
    }

    fn paneAt(a: *App, px: i32, py: i32) ?*Pane {
        for (a.pane_rects.items) |pr| {
            if (pr.rect.contains(px, py)) return a.findPane(pr.id);
        }
        return null;
    }

    fn clearDrags(a: *App) void {
        a.drag_divider = null;
        a.drag_tab = null;
        a.drag_scrollbar_pane = null;
    }

    fn redraw(a: *App) void {
        a.dirty.store(true, .release);
    }

    fn writeInput(a: *App, active_pane: *Pane, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (!a.broadcast_input) {
            active_pane.pty.write(bytes);
            return;
        }
        for (a.panes.items) |pane| {
            if (a.workspace.activeTabContainsPane(pane.id)) pane.pty.write(bytes);
        }
    }

    fn setBroadcastInput(a: *App, on: bool) void {
        if (a.broadcast_input == on) return;
        a.broadcast_input = on;
        a.workspace.show_single_tab_bar = (a.cfg.modules.mux.show_tab_bar == .always) or on;
        a.relayout();
    }

    fn spawnPane(a: *App, argv: []const []const u8, cwd: ?[]const u8, prof_env: []const [2][]const u8, cols: usize, lines: usize) !*Pane {
        var pcfg = a.cfg;
        pcfg.cols = cols;
        pcfg.lines = lines;
        var extra: std.ArrayList([2][]const u8) = .empty;
        defer extra.deinit(a.gpa);
        var owned_script: ?[]u8 = null;
        defer if (owned_script) |s| a.gpa.free(s);
        var mod_argv: std.ArrayList([]const u8) = .empty;
        defer mod_argv.deinit(a.gpa);
        try extra.append(a.gpa, .{ "TERM", if (pcfg.term.len > 0) pcfg.term else "xterm-256color" });
        try extra.append(a.gpa, .{ "COLORTERM", "truecolor" });
        try extra.append(a.gpa, .{ "TERM_PROGRAM", "zterm" });
        if (a.listen_pipe) |lp| try extra.append(a.gpa, .{ "ZTERM_LISTEN_SOCKET", lp });
        var effective_argv = argv;
        if (pcfg.modules.shell_integration.enabled and pcfg.modules.shell_integration.auto_inject and argv.len == 1 and isPowerShellExe(argv[0])) {
            if (findShellIntegrationDir(a.gpa, a.env)) |si_dir| {
                defer a.gpa.free(si_dir);
                owned_script = try std.fmt.allocPrint(a.gpa, "{s}\\zterm.ps1", .{si_dir});
                try extra.append(a.gpa, .{ "ZTERM_SHELL_INTEGRATION", "1" });
                try extra.append(a.gpa, .{ "ZTERM_SHELL_INTEGRATION_SCRIPT", owned_script.? });
                try mod_argv.appendSlice(a.gpa, &.{
                    argv[0],
                    "-NoExit",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-Command",
                    "try { . $env:ZTERM_SHELL_INTEGRATION_SCRIPT } catch {}",
                });
                effective_argv = mod_argv.items;
            }
        }
        for (pcfg.env) |e| try extra.append(a.gpa, e);
        for (prof_env) |e| try extra.append(a.gpa, e);

        var pty = try Pty.spawnWithEnv(a.gpa, a.env, extra.items, effective_argv, cwd, cols, lines);
        errdefer pty.close();

        var state = try appmod.State.init(a.gpa, pcfg);
        errdefer state.deinit();
        state.font_size = a.font_size;
        state.focused = a.focused;
        state.term.cell_w = a.font.cell_w;
        state.term.cell_h = a.font.cell_h;
        state.term.graphics.cell_w = a.font.cell_w;
        state.term.graphics.cell_h = a.font.cell_h;
        state.term.graphics.file_loader = kittyFileLoader;

        const pid = a.next_pane_id;
        a.next_pane_id += 1;
        const p = try a.gpa.create(Pane);
        errdefer a.gpa.destroy(p);
        p.* = .{
            .id = pid,
            .app = a,
            .state = state,
            .pty = pty,
        };
        try p.pty.start();
        const th = c.CreateThread(null, 0, Pane.reader, p, 0, null);
        if (th == null) return error.Thread;
        p.reader_thread = th;
        try a.panes.append(a.gpa, p);
        return p;
    }

    fn discardSpawnedPane(a: *App, p: *Pane) void {
        for (a.panes.items, 0..) |item, idx| {
            if (item == p) {
                _ = a.panes.swapRemove(idx);
                break;
            }
        }
        p.destroy();
    }

    fn applyProfileToPane(a: *App, p: *Pane, prof: *const config.Profile, tab_idx: ?usize) void {
        if (prof.theme) |tname| {
            var t_arena = std.heap.ArenaAllocator.init(a.gpa);
            defer t_arena.deinit();
            if (config.themes.resolveTheme(t_arena.allocator(), a.sys, tname)) |entry| {
                var tfx: appmod.Effects = .{};
                p.acquire();
                if (entry.is_dark) {
                    p.state.dark_palette = entry.palette;
                } else {
                    p.state.light_palette = entry.palette;
                }
                p.state.term.base_colors = entry.palette;
                p.state.term.colors = entry.palette;
                p.state.term.palette_gen +%= 1;
                p.state.term.setColorScheme(entry.is_dark);
                if (p.state.term.reply.items.len > 0) {
                    tfx.appendWrite(p.state.term.reply.items);
                    p.state.term.reply.clearRetainingCapacity();
                }
                p.unlock();
                if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
            }
        }
        if (prof.title) |t| {
            if (tab_idx) |ti| a.workspace.renameTab(ti, t) catch {};
        }
        if (prof.opacity) |op| {
            a.cfg.opacity = std.math.clamp(op, 0.10, 1.0);
            a.applyOpacity();
        }
    }

    fn newTab(a: *App, argv: ?[]const []const u8) void {
        a.clearDrags();
        const ap = a.activePane();
        const cwd_owned = App.paneCwd(a, ap.id, a.gpa);
        defer if (cwd_owned) |d| a.gpa.free(d);
        const cmd = argv orelse a.cfg.shell;
        const p = a.spawnPane(cmd, cwd_owned orelse a.cfg.cwd, &.{}, ap.state.term.main.cols, ap.state.term.main.lines) catch
            a.spawnPane(cmd, a.cfg.cwd, &.{}, ap.state.term.main.cols, ap.state.term.main.lines) catch
            a.spawnPane(cmd, null, &.{}, ap.state.term.main.cols, ap.state.term.main.lines) catch return;
        a.workspace.newTab(p.id) catch {
            a.discardSpawnedPane(p);
            return;
        };
        a.relayout();
    }

    fn newTabWithProfile(a: *App, prof: *const config.Profile, argv_override: ?[]const []const u8) void {
        a.clearDrags();
        const ap = a.activePane();
        const cmd = argv_override orelse prof.shell orelse a.cfg.shell;
        const cwd = prof.cwd orelse a.cfg.cwd;
        const p = a.spawnPane(cmd, cwd, prof.env, ap.state.term.main.cols, ap.state.term.main.lines) catch return;
        a.workspace.newTab(p.id) catch {
            a.discardSpawnedPane(p);
            return;
        };
        a.applyProfileToPane(p, prof, a.workspace.active_tab);
        a.relayout();
    }

    fn splitPane(a: *App, dir: mux.SplitDir) void {
        a.clearDrags();
        const ap = a.activePane();
        const cwd_owned = App.paneCwd(a, ap.id, a.gpa);
        defer if (cwd_owned) |d| a.gpa.free(d);
        const cols = if (dir == .horizontal) @max(2, ap.state.term.main.cols / 2) else ap.state.term.main.cols;
        const lines = if (dir == .vertical) @max(1, ap.state.term.main.lines / 2) else ap.state.term.main.lines;
        const p = a.spawnPane(a.cfg.shell, cwd_owned orelse a.cfg.cwd, &.{}, cols, lines) catch
            a.spawnPane(a.cfg.shell, a.cfg.cwd, &.{}, cols, lines) catch
            a.spawnPane(a.cfg.shell, null, &.{}, cols, lines) catch return;
        a.workspace.split(dir, p.id) catch {
            a.discardSpawnedPane(p);
            return;
        };
        a.relayout();
    }

    fn closePane(a: *App, p: *Pane, force: bool) void {
        if (!force) {
            const tab = &a.workspace.tabs.items[a.workspace.active_tab];
            if (tab.pinned and tab.root.* == .leaf and tab.root.leaf == p.id) return;
        }
        a.clearDrags();
        for (a.panes.items, 0..) |item, idx| {
            if (item == p) {
                _ = a.panes.swapRemove(idx);
                break;
            }
        }
        const next = a.workspace.closePane(p.id);
        p.destroy();
        if (next == null or a.panes.items.len == 0) {
            a.should_quit = true;
            return;
        }
        a.relayout();
    }

    fn reapClosedPanes(a: *App) bool {
        var i: usize = 0;
        while (i < a.panes.items.len) {
            const p = a.panes.items[i];
            if (p.pty_closed.load(.acquire) or p.pty.exited()) {
                a.closePane(p, true);
                if (a.panes.items.len == 0) return true;
                continue;
            }
            i += 1;
        }
        return a.panes.items.len == 0;
    }

    fn syncActivePaneProgress(a: *App) void {
        if (a.panes.items.len == 0 or !a.cfg.modules.notifications.progress_bar) return;
        const ap = a.activePane();
        ap.acquire();
        const prog = ap.state.term.progress;
        ap.unlock();
        a.taskbar.set(a.hwnd, prog);
    }

    fn relayout(a: *App) void {
        if (a.panes.items.len == 0) return;
        const vp: mux.Rect = .{ .x = 0, .y = 0, .w = @intCast(a.renderer.gpu.getWidth()), .h = @intCast(a.renderer.gpu.getHeight()) };
        a.workspace.layout(vp, a.tabBarH(), a.splitGap(), &a.pane_rects) catch return;
        for (a.pane_rects.items) |pr| {
            if (a.findPane(pr.id)) |p| p.updateGeom(pr.rect, &a.font);
        }
        a.syncActivePaneProgress();
        a.renderer.cache_valid = false;
        a.redraw();
    }

    fn syncGpuAndFont(a: *App) void {
        a.font.ligatures = a.cfg.ligatures and a.cfg.modules.ligatures.enabled;
        a.font.color_emoji = a.cfg.modules.color_emoji.enabled;
        a.renderer.gpu.setGammaBlending(a.cfg.modules.renderer.gamma_blending);
        a.renderer.gpu.setTextContrast(a.cfg.font_contrast);
        const eff_op = if (a.cfg.modules.appearance.enabled) a.cfg.opacity else 1.0;
        a.renderer.gpu.setOpacity(eff_op, a.cfg.opacity_cells);
    }

    fn applyAutoThemeIfNeeded(a: *App) void {
        if (a.cfg.modules.theme.mode != .auto) return;
        const is_dark = detectWindowsDarkTheme();
        applyDwmDarkMode(a.hwnd, is_dark);
        for (a.panes.items) |p| {
            var tfx: appmod.Effects = .{};
            p.acquire();
            p.state.setTheme(is_dark, &tfx);
            p.unlock();
            if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
        }
        a.renderer.cache_valid = false;
        a.redraw();
    }

    fn collectPaneImages(a: *App, p: *Pane, rect: mux.Rect, offset: usize) void {
        if (!a.cfg.modules.graphics.enabled) return;
        const g = p.state.term.screen();
        if (p.state.term.graphics.placements.items.len == 0) return;
        const first = g.history() - @min(offset, g.history());
        const first_id = g.evicted + first;
        const last_id = first_id + g.lines;
        const cw: i32 = @intCast(a.font.cell_w);
        const ch: i32 = @intCast(a.font.cell_h);
        for (p.state.term.graphics.placements.items) |pl| {
            if (pl.row_id + pl.rows <= first_id or pl.row_id >= last_id) continue;
            const img = p.state.term.graphics.images.getPtr(pl.image_id) orelse continue;
            const row_off: i32 = @intCast(@as(i64, @intCast(pl.row_id)) - @as(i64, @intCast(first_id)));
            const raw_im: DrawImage = .{
                .id = img.id ^ (@as(u32, p.id) << 24),
                .gen = img.gen,
                .dst_x = rect.x + p.pad_x_eff + @as(i32, @intCast(pl.col)) * cw,
                .dst_y = rect.y + p.pad_y_eff + row_off * ch,
                .dst_w = @as(i32, @intCast(pl.cols)) * cw,
                .dst_h = @as(i32, @intCast(pl.rows)) * ch,
                .src_x = pl.src_x,
                .src_y = pl.src_y,
                .src_w = pl.src_w,
                .src_h = pl.src_h,
                .img_w = img.width,
                .img_h = img.height,
                .rgba = img.rgba,
                .z_index = pl.z_index,
            };
            if (rendermod.clipDrawImage(raw_im, rect.x, rect.y, rect.w, rect.h)) |clipped| {
                a.draw_images.append(a.gpa, clipped) catch return;
            }
        }
    }

    fn pipeText(a: *App, text: []const u8) void {
        if (text.len == 0) return;
        a.pipe_seq += 1;
        var tbuf: [1024]u16 = undefined;
        const tlen = c.GetTempPathW(tbuf.len, &tbuf);
        const tdir = if (tlen > 0 and tlen < tbuf.len)
            (std.unicode.utf16LeToUtf8Alloc(a.gpa, tbuf[0..tlen]) catch return)
        else
            (a.gpa.dupe(u8, ".") catch return);
        defer a.gpa.free(tdir);
        const path = std.fmt.allocPrint(a.gpa, "{s}zterm-pipe-{d}-{d}.txt", .{ tdir, c.GetCurrentProcessId(), a.pipe_seq }) catch return;
        defer a.gpa.free(path);
        std.Io.Dir.cwd().writeFile(a.sys.io, .{ .sub_path = path, .data = text }) catch return;

        if (a.cfg.modules.shell_integration.pipe_pager.len > 0) {
            const pager_cmd = std.fmt.allocPrint(a.gpa, "{s} \"{s}\"", .{ a.cfg.modules.shell_integration.pipe_pager, path }) catch return;
            defer a.gpa.free(pager_cmd);
            a.newTab(&.{ "cmd.exe", "/c", pager_cmd });
        } else {
            const ps_cmd = std.fmt.allocPrint(
                a.gpa,
                "Get-Content -LiteralPath '{s}' -Encoding UTF8 -Raw; Remove-Item -LiteralPath '{s}' -Force -ErrorAction SilentlyContinue; Read-Host 'Press Enter to close'",
                .{ path, path },
            ) catch return;
            defer a.gpa.free(ps_cmd);
            a.newTab(&.{ "powershell.exe", "-NoProfile", "-Command", ps_cmd });
        }
    }

    fn updateImePos(a: *App) void {
        if (a.panes.items.len == 0) return;
        const himc = c.ImmGetContext(a.hwnd) orelse return;
        defer _ = c.ImmReleaseContext(a.hwnd, himc);
        const p = a.activePane();
        p.acquire();
        const cx = p.state.term.cur.pos.x;
        const cy = p.state.term.cur.pos.y;
        const px: i32 = p.rect.x + p.pad_x_eff + @as(i32, @intCast(cx * a.font.cell_w));
        const py: i32 = p.rect.y + p.pad_y_eff + @as(i32, @intCast(cy * a.font.cell_h));
        p.unlock();
        const cf: c.COMPOSITIONFORM = .{
            .dwStyle = c.CFS_POINT,
            .ptCurrentPos = .{ .x = px, .y = py },
            .rcArea = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
        };
        _ = c.ImmSetCompositionWindow(himc, @constCast(&cf));
        const cand: c.CANDIDATEFORM = .{
            .dwIndex = 0,
            .dwStyle = c.CFS_EXCLUDE,
            .ptCurrentPos = .{ .x = px, .y = py + @as(i32, @intCast(a.font.cell_h)) },
            .rcArea = .{ .left = px, .top = py, .right = px + @as(i32, @intCast(a.font.cell_w)), .bottom = py + @as(i32, @intCast(a.font.cell_h)) },
        };
        _ = c.ImmSetCandidateWindow(himc, @constCast(&cand));
    }

    fn handleImeComposition(a: *App, lp: c.LPARAM) void {
        if (a.panes.items.len == 0) return;
        const flags: c.DWORD = @intCast(@as(usize, @bitCast(lp)) & 0xffffffff);
        const himc = c.ImmGetContext(a.hwnd) orelse return;
        defer _ = c.ImmReleaseContext(a.hwnd, himc);
        if ((flags & c.GCS_RESULTSTR) != 0) {
            a.ime_preedit.clearRetainingCapacity();
            a.redraw();
        }
        if ((flags & c.GCS_COMPSTR) != 0) {
            a.ime_preedit.clearRetainingCapacity();
            const byte_len = c.ImmGetCompositionStringW(himc, c.GCS_COMPSTR, null, 0);
            if (byte_len > 0) {
                const u16_len: usize = @intCast(@divTrunc(byte_len, 2));
                const buf = a.gpa.alloc(u16, u16_len) catch return;
                defer a.gpa.free(buf);
                _ = c.ImmGetCompositionStringW(himc, c.GCS_COMPSTR, buf.ptr, @intCast(byte_len));
                if (std.unicode.utf16LeToUtf8Alloc(a.gpa, buf) catch null) |utf8| {
                    defer a.gpa.free(utf8);
                    a.ime_preedit.appendSlice(a.gpa, utf8) catch {};
                }
            }
            a.updateImePos();
            a.redraw();
        }
    }

    fn recordLatency(a: *App) void {
        if (!a.log_latency or a.last_input_qpc == 0 or a.qpc_freq <= 0) return;
        var now: c.LARGE_INTEGER = undefined;
        _ = c.QueryPerformanceCounter(&now);
        const delta = now.QuadPart - a.last_input_qpc;
        if (delta > 0) {
            const us = @divTrunc(@as(i128, delta) * 1_000_000, a.qpc_freq);
            var msg_buf: [64]u8 = undefined;
            if (std.fmt.bufPrint(&msg_buf, "latency: {d} us\n", .{us}) catch null) |msg| {
                writeConsole(true, msg);
            }
        }
        a.last_input_qpc = 0;
    }

    fn handlePaneEvents(a: *App, p: *Pane, is_active: bool) void {
        const e = p.state.term.events;
        p.state.term.events = .{};
        if (is_active and e.title and p.state.cfg.dynamic_title) {
            if (std.unicode.utf8ToUtf16LeAllocZ(a.gpa, p.state.term.title.items) catch null) |w| {
                defer a.gpa.free(w);
                _ = c.SetWindowTextW(a.hwnd, w.ptr);
            }
        }
        if (e.clipboard_set) a.setClipboard(p.state.term.clipboard.items);
        if (e.clipboard_get) {
            if (a.getClipboard()) |txt| {
                defer a.gpa.free(txt);
                if (appmod.State.formatOsc52Reply(a.gpa, txt)) |reply| {
                    defer a.gpa.free(reply);
                    p.pty.write(reply);
                } else |_| {}
            } else {
                if (appmod.State.formatOsc52Reply(a.gpa, "")) |reply| {
                    defer a.gpa.free(reply);
                    p.pty.write(reply);
                } else |_| {}
            }
        }
        if (e.bell) {
            if (a.cfg.bell_duration_ms > 0) a.bell_until_ms = c.GetTickCount64() + a.cfg.bell_duration_ms;
            if (a.cfg.bell_command.len > 0) a.launch(a.cfg.bell_command) else _ = c.MessageBeep(0);
        }
        if (e.notification and a.cfg.modules.notifications.enabled) {
            if (!a.cfg.modules.notifications.only_unfocused or !(a.focused and p.state.focused)) {
                _ = c.FlashWindow(a.hwnd, 1);
                a.notifier.notify(p.state.term.notification.title.items, p.state.term.notification.body.items, p.state.term.notification.urgency);
            }
        }
        if (e.progress and is_active and a.cfg.modules.notifications.progress_bar) {
            a.taskbar.set(a.hwnd, p.state.term.progress);
        }
        if (e.cmd_started or e.cmd_finished) {
            if (p.state.pollCommandTiming(c.GetTickCount64(), e.cmd_started, e.cmd_finished)) |msg| {
                if (a.cfg.modules.notifications.enabled and (!a.cfg.modules.notifications.only_unfocused or !(a.focused and p.state.focused))) {
                    _ = c.FlashWindow(a.hwnd, 1);
                    a.notifier.notify(msg[0], msg[1], 1);
                }
            }
        }
    }

    fn render(a: *App) void {
        if (a.panes.items.len == 0) return;
        a.dirty.store(false, .release);
        const gw: i32 = @intCast(a.renderer.gpu.getWidth());
        const gh: i32 = @intCast(a.renderer.gpu.getHeight());
        const vp: mux.Rect = .{ .x = 0, .y = 0, .w = gw, .h = gh };
        a.workspace.layout(vp, a.tabBarH(), a.splitGap(), &a.pane_rects) catch return;
        if (a.pane_rects.items.len == 0) return;

        const show_bar = a.workspace.tabBarVisible(a.tabBarH());
        const single = !show_bar and a.pane_rects.items.len == 1;
        var bg = a.cfg.colors.bg;
        var active_colors = a.cfg.colors;

        const preedit: ?[]const u8 = if (a.cfg.modules.ime.enabled and a.ime_preedit.items.len > 0) a.ime_preedit.items else null;
        a.draw_images.clearRetainingCapacity();
        if (single) {
            const p = a.findPane(a.pane_rects.items[0].id) orelse return;
            p.acquire();
            if (p.state.syncWait(c.GetTickCount64())) {
                p.unlock();
                a.redraw();
                c.Sleep(1);
                return;
            }
            a.handlePaneEvents(p, true);
            bg = p.state.term.colors.bg;
            a.collectPaneImages(p, p.rect, p.state.offset);
            var fr = p.state.frame(p.rect.x + p.pad_x_eff, p.rect.y + p.pad_y_eff);
            fr.preedit = preedit;
            const built = a.renderer.build(&p.state.term, &a.font, fr);
            p.unlock();
            built catch return;
        } else {
            a.renderer.beginMulti();
            const multi_pane = a.pane_rects.items.len > 1;
            for (a.pane_rects.items) |pr| {
                const p = a.findPane(pr.id) orelse continue;
                p.acquire();
                a.handlePaneEvents(p, pr.focused);
                if (pr.focused) {
                    bg = p.state.term.colors.bg;
                    active_colors = p.state.term.colors;
                }
                a.collectPaneImages(p, pr.rect, p.state.offset);
                var fr = p.state.frame(pr.rect.x + p.pad_x_eff, pr.rect.y + p.pad_y_eff);
                if (pr.focused) fr.preedit = preedit;
                fr.focused = fr.focused and pr.focused;
                fr.dim_opacity = if (multi_pane and !pr.focused) a.cfg.modules.mux.unfocused_split_opacity else 1.0;
                a.renderer.addPane(&p.state.term, &a.font, fr, pr.rect.x, pr.rect.y, pr.rect.w, pr.rect.h, multi_pane) catch {};
                p.unlock();
            }
            if (show_bar) {
                a.tab_infos.clearRetainingCapacity();
                for (a.workspace.tabs.items, 0..) |tab, ti| {
                    const tp = a.findPane(tab.active_pane);
                    const pane_title = if (tp) |p|
                        (if (p.state.term.title.items.len > 0) p.state.term.title.items else "shell")
                    else
                        "shell";
                    a.tab_infos.append(a.gpa, .{
                        .title = tab.title orelse pane_title,
                        .active = ti == a.workspace.active_tab,
                        .zoomed = tab.zoomed,
                        .pinned = tab.pinned,
                        .broadcast = a.broadcast_input and ti == a.workspace.active_tab,
                    }) catch {};
                }
                a.renderer.addTabBar(&a.font, a.tab_infos.items, gw, a.tabBarH(), active_colors) catch {};
            }
        }

        if (a.renderer.atlas_full) {
            a.renderer.clearAtlas();
            a.redraw();
            return;
        }
        if (a.bell_until_ms > 0) {
            const now_m = c.GetTickCount64();
            if (now_m < a.bell_until_ms and a.cfg.bell_duration_ms > 0) {
                const rem = a.bell_until_ms - now_m;
                const alpha: u8 = @intCast(@min(96, (rem * 96) / a.cfg.bell_duration_ms));
                if (alpha > 0) {
                    a.renderer.overlay.append(a.gpa, .{
                        .x = 0,
                        .y = 0,
                        .w = @intCast(@max(0, gw)),
                        .h = @intCast(@max(0, gh)),
                        .kind = .solid,
                        .color = .{ a.cfg.bell_color.r, a.cfg.bell_color.g, a.cfg.bell_color.b, alpha },
                    }) catch {};
                    a.redraw();
                }
            } else {
                a.bell_until_ms = 0;
            }
        }
        a.renderer.gpu.presentWithImages(bg, a.renderer.back.items, a.renderer.front.items, a.renderer.overlay.items, a.draw_images.items) catch |e| std.log.err("present: {t}", .{e});
        if (a.pty_dirty_seen) {
            a.pty_dirty_seen = false;
            a.recordLatency();
        }
    }

    /// Another process (clipboard history, remote desktop) may hold the clipboard for a moment: retry briefly.
    fn openClipboard(a: *App) bool {
        for (0..10) |i| {
            if (i > 0) c.Sleep(5);
            if (c.OpenClipboard(a.hwnd) != 0) return true;
        }
        return false;
    }

    fn setClipboard(a: *App, text: []const u8) void {
        const w = std.unicode.utf8ToUtf16LeAllocZ(a.gpa, text) catch return;
        defer a.gpa.free(w);
        const mem = c.GlobalAlloc(c.GMEM_MOVEABLE, (w.len + 1) * 2) orelse return;
        const dst: [*]u16 = @ptrCast(@alignCast(c.GlobalLock(mem) orelse return));
        @memcpy(dst[0 .. w.len + 1], w[0 .. w.len + 1]);
        _ = c.GlobalUnlock(mem);
        if (!a.openClipboard()) {
            _ = c.GlobalFree(mem);
            return;
        }
        defer _ = c.CloseClipboard();
        _ = c.EmptyClipboard();
        if (c.SetClipboardData(c.CF_UNICODETEXT, mem) == null) _ = c.GlobalFree(mem);
    }

    fn getClipboard(a: *App) ?[]u8 {
        if (!a.openClipboard()) return null;
        defer _ = c.CloseClipboard();
        const h = c.GetClipboardData(c.CF_UNICODETEXT) orelse return null;
        const src: [*:0]const u16 = @ptrCast(@alignCast(c.GlobalLock(h) orelse return null));
        defer _ = c.GlobalUnlock(h);
        return std.unicode.utf16LeToUtf8Alloc(a.gpa, std.mem.span(src)) catch null;
    }

    fn paste(a: *App, p: *Pane) void {
        if (!a.openClipboard()) return;
        defer _ = c.CloseClipboard();
        const h = c.GetClipboardData(c.CF_UNICODETEXT) orelse return;
        const src: [*:0]const u16 = @ptrCast(@alignCast(c.GlobalLock(h) orelse return));
        defer _ = c.GlobalUnlock(h);
        const text = std.unicode.utf16LeToUtf8Alloc(a.gpa, std.mem.span(src)) catch return;
        defer a.gpa.free(text);
        p.acquire();
        const safe = p.state.submitPaste(text);
        const bracketed = p.state.term.modes.bracketed_paste;
        if (safe) p.state.resetToBottom();
        p.unlock();
        if (!safe) {
            a.redraw();
            return;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a.gpa);
        appmod.State.formatPaste(a.gpa, text, bracketed, &out) catch return;
        a.writeInput(p, out.items);
        a.redraw();
    }

    fn copy(a: *App, p: *Pane) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a.gpa);
        p.acquire();
        const ok = p.state.copySelection(a.gpa, true, &out) catch false;
        p.unlock();
        if (ok) a.setClipboard(out.items);
    }

    fn applyOpacity(a: *App) void {
        const eff_op = if (a.cfg.modules.appearance.enabled) a.cfg.opacity else 1.0;
        a.renderer.gpu.setOpacity(eff_op, a.cfg.opacity_cells);
        if (!a.cfg.blur) {
            const ex = c.GetWindowLongPtrW(a.hwnd, c.GWL_EXSTYLE);
            if (eff_op < 0.999) {
                _ = c.SetWindowLongPtrW(a.hwnd, c.GWL_EXSTYLE, ex | c.WS_EX_LAYERED);
                _ = SetLayeredWindowAttributes(a.hwnd, 0, @intFromFloat(@round(eff_op * 255.0)), 2);
            } else if ((ex & c.WS_EX_LAYERED) != 0) {
                _ = c.SetWindowLongPtrW(a.hwnd, c.GWL_EXSTYLE, ex & ~@as(c.LONG_PTR, c.WS_EX_LAYERED));
            }
        }
    }

    fn applyThemeEntry(a: *App, entry: config.themes.ThemeEntry, commit: bool) void {
        for (a.panes.items) |p| {
            var tfx: appmod.Effects = .{};
            p.acquire();
            if (commit) {
                if (entry.is_dark) {
                    p.state.dark_palette = entry.palette;
                } else {
                    p.state.light_palette = entry.palette;
                }
                p.preview_saved_palette = null;
            }
            p.state.term.base_colors = entry.palette;
            p.state.term.colors = entry.palette;
            p.state.term.palette_gen +%= 1;
            p.state.term.setColorScheme(entry.is_dark);
            if (p.state.term.reply.items.len > 0) {
                tfx.appendWrite(p.state.term.reply.items);
                p.state.term.reply.clearRetainingCapacity();
            }
            p.unlock();
            if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
        }
        if (commit) a.cfg.colors = entry.palette;
        a.renderer.cache_valid = false;
        a.redraw();
    }

    fn revertThemePreview(a: *App) void {
        for (a.panes.items) |p| {
            var tfx: appmod.Effects = .{};
            p.acquire();
            if (p.preview_saved_palette) |pal| {
                p.state.term.base_colors = pal;
                p.state.term.colors = pal;
                p.state.term.palette_gen +%= 1;
                p.state.term.setColorScheme(p.preview_saved_dark);
                p.preview_saved_palette = null;
                if (p.state.term.reply.items.len > 0) {
                    tfx.appendWrite(p.state.term.reply.items);
                    p.state.term.reply.clearRetainingCapacity();
                }
            }
            p.unlock();
            if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
        }
        a.renderer.cache_valid = false;
        a.redraw();
    }

    fn paneCwd(ctx: ?*anyopaque, pid: mux.PaneId, gpa: std.mem.Allocator) ?[]u8 {
        const a: *App = @ptrCast(@alignCast(ctx.?));
        const p = a.findPane(pid) orelse return null;
        p.acquire();
        const osc7 = if (p.state.term.cwd.items.len > 0) gpa.dupe(u8, p.state.term.cwd.items) catch null else null;
        p.unlock();
        if (osc7) |raw| {
            defer gpa.free(raw);
            if (shell_ui.parseOsc7WindowsPath(gpa, raw)) |decoded| return decoded;
        }
        if (a.cfg.cwd) |cwd| return gpa.dupe(u8, cwd) catch null;
        return null;
    }

    fn resolveSessionPath(a: *const App, override: ?[]const u8) ![]u8 {
        if (override) |p| if (p.len > 0) return a.gpa.dupe(u8, p);
        if (a.session_path_override) |p| if (p.len > 0) return a.gpa.dupe(u8, p);
        if (a.cfg.session_file.len > 0) return a.gpa.dupe(u8, a.cfg.session_file);
        const base = a.env.get("LOCALAPPDATA") orelse a.env.get("APPDATA") orelse a.env.get("USERPROFILE") orelse ".";
        return std.fmt.allocPrint(a.gpa, "{s}\\zterm\\session.txt", .{base});
    }

    fn saveSession(a: *App, path_override: ?[]const u8) !void {
        const path = try a.resolveSessionPath(path_override);
        defer a.gpa.free(path);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a.gpa);
        try appmod.session.serialize(a.gpa, &a.workspace, a, paneCwd, &buf);
        if (std.fs.path.dirname(path)) |dir| {
            if (dir.len > 0) try std.Io.Dir.cwd().createDirPath(a.sys.io, dir);
        }
        try std.Io.Dir.cwd().writeFile(a.sys.io, .{ .sub_path = path, .data = buf.items });
    }

    fn instantiateSavedNode(a: *App, sn: *const appmod.session.SavedNode, new_panes: *std.ArrayList(*Pane), active_idx: usize, active_id: *?mux.PaneId) !*mux.Node {
        switch (sn.*) {
            .leaf => |lf| {
                const cwd: ?[]const u8 = if (lf.cwd.len > 0) lf.cwd else a.cfg.cwd;
                const p = try a.spawnPane(a.cfg.shell, cwd, &.{}, a.cfg.cols, a.cfg.lines);
                try new_panes.append(a.gpa, p);
                if (lf.id == active_idx or active_id.* == null) active_id.* = p.id;
                const n = try a.gpa.create(mux.Node);
                n.* = .{ .leaf = p.id };
                return n;
            },
            .split => |sp| {
                const na = try a.instantiateSavedNode(sp.a, new_panes, active_idx, active_id);
                const nb = try a.instantiateSavedNode(sp.b, new_panes, active_idx, active_id);
                const n = try a.gpa.create(mux.Node);
                n.* = .{ .split = .{ .dir = sp.dir, .ratio = sp.ratio, .a = na, .b = nb } };
                return n;
            },
        }
    }

    fn restoreSession(a: *App, path_override: ?[]const u8) !void {
        const path = try a.resolveSessionPath(path_override);
        defer a.gpa.free(path);
        const text = try std.Io.Dir.cwd().readFileAlloc(a.sys.io, path, a.gpa, .limited(4 << 20));
        defer a.gpa.free(text);
        var sess = try appmod.session.parse(a.gpa, text);
        defer sess.deinit(a.gpa);
        if (sess.tabs.items.len == 0) return;

        const old_len = a.panes.items.len;
        var new_panes: std.ArrayList(*Pane) = .empty;
        defer new_panes.deinit(a.gpa);
        var new_tabs: std.ArrayList(mux.Tab) = .empty;
        defer new_tabs.deinit(a.gpa);
        for (sess.tabs.items) |st| {
            var active_id: ?mux.PaneId = null;
            const root = try a.instantiateSavedNode(st.root, &new_panes, st.active_pane_idx, &active_id);
            const title_dup: ?[]u8 = if (st.title) |t| (if (t.len > 0) try a.gpa.dupe(u8, t) else null) else null;
            try new_tabs.append(a.gpa, .{
                .root = root,
                .active_pane = active_id orelse 1,
                .zoomed = st.zoomed,
                .pinned = st.pinned,
                .title = title_dup,
            });
        }
        a.clearDrags();
        a.workspace.replaceTabs(new_tabs.items, sess.active_tab);
        var old_panes: std.ArrayList(*Pane) = .empty;
        defer old_panes.deinit(a.gpa);
        for (0..old_len) |_| old_panes.append(a.gpa, a.panes.orderedRemove(0)) catch {};
        for (old_panes.items) |op| op.destroy();
        a.relayout();
    }

    fn openConfigEditor(a: *App) void {
        const ap = a.activePane();
        if (a.editor_saved_cfg == null) {
            a.editor_saved_cfg = a.cfg;
            a.editor_saved_font_size = a.font_size;
            a.editor_saved_panes.clearRetainingCapacity();
            for (a.panes.items) |pane| {
                pane.acquire();
                a.editor_saved_panes.append(a.gpa, .{
                    .id = pane.id,
                    .cfg = pane.state.cfg,
                    .font_size = pane.state.font_size,
                    .base_colors = pane.state.term.base_colors,
                    .dark_palette = pane.state.dark_palette,
                    .light_palette = pane.state.light_palette,
                    .is_dark = pane.state.term.is_dark,
                }) catch {};
                pane.unlock();
            }
        }
        var t_arena = std.heap.ArenaAllocator.init(a.gpa);
        defer t_arena.deinit();
        const themes = config.themes.listThemes(t_arena.allocator(), a.sys) catch &config.themes.builtins;
        var names: std.ArrayList([]const u8) = .empty;
        for (themes) |t| names.append(t_arena.allocator(), t.name) catch {};
        const cur_theme: []const u8 = a.cfg.color_scheme orelse (if (ap.state.term.is_dark) "dark" else "light");

        ap.acquire();
        ap.state.editor.open(a.gpa, &a.cfg, cur_theme, names.items);
        ap.state.overlay_gen +%= 1;
        ap.unlock();
        a.redraw();
    }

    fn previewConfigEditor(a: *App) void {
        const ap = a.activePane();
        ap.acquire();
        const d = &ap.state.editor.draft;
        const fam_dup = a.gpa.dupe(u8, d.font_family.items) catch null;
        const title_dup = a.gpa.dupe(u8, d.title.items) catch null;
        const theme_copy = a.gpa.dupe(u8, d.theme_name.items) catch null;

        const old_fam = a.cfg.font_family;
        const old_ox = a.cfg.font_offset_x;
        const old_oy = a.cfg.font_offset_y;
        const old_sz = a.font_size;

        if (fam_dup) |fd| {
            if (a.editor_owned_font_family) |prev| a.gpa.free(prev);
            a.editor_owned_font_family = fd;
            a.cfg.font_family = fd;
        }
        if (title_dup) |td| {
            if (a.editor_owned_title) |prev| a.gpa.free(prev);
            a.editor_owned_title = td;
            a.cfg.title = td;
        }
        a.cfg.opacity = d.opacity;
        a.cfg.opacity_cells = d.opacity_cells;
        a.cfg.blur = d.blur;
        a.cfg.pad_x = d.pad_x;
        a.cfg.pad_y = d.pad_y;
        a.cfg.dynamic_padding = d.dynamic_padding;
        a.cfg.font_size = d.font_size;
        a.cfg.font_offset_x = d.offset_x;
        a.cfg.font_offset_y = d.offset_y;
        a.cfg.cursor.shape = d.cursor_shape;
        a.cfg.cursor.blink = d.cursor_blink;
        a.cfg.blink_interval = d.blink_interval;
        a.cfg.unfocused_hollow = d.unfocused_hollow;
        a.cfg.history = d.history;
        a.cfg.scroll_multiplier = d.scroll_multiplier;
        a.cfg.copy_on_select = d.copy_on_select;
        a.cfg.dynamic_title = d.dynamic_title;
        a.cfg.live_reload = d.live_reload;
        a.cfg.save_session = d.save_session;
        a.cfg.modules.appearance.opacity = d.opacity;
        a.cfg.modules.appearance.opacity_cells = d.opacity_cells;
        a.cfg.modules.appearance.blur = d.blur;
        a.cfg.modules.mux.show_tab_bar = d.show_tab_bar;
        a.cfg.modules.mux.split_gap = d.split_gap;
        a.cfg.modules.links.enabled = d.mod_links;
        a.cfg.modules.hints.enabled = d.mod_hints;
        a.cfg.modules.search.enabled = d.mod_search;
        a.cfg.modules.vi_mode.enabled = d.mod_vi_mode;
        a.cfg.modules.command_palette.enabled = d.mod_command_palette;
        a.cfg.modules.mux.enabled = d.mod_mux;
        a.cfg.modules.shell_integration.enabled = d.mod_shell_integration;
        a.cfg.modules.notifications.enabled = d.mod_notifications;
        a.cfg.modules.paste_guard.enabled = d.mod_paste_guard;
        a.cfg.modules.graphics.enabled = d.mod_graphics;
        a.cfg.modules.boxdraw.enabled = d.mod_boxdraw;
        a.cfg.modules.color_emoji.enabled = d.mod_color_emoji;
        a.cfg.modules.kitty_keyboard.enabled = d.mod_kitty_keyboard;

        const want_sz = d.font_size;
        const need_font = !std.mem.eql(u8, old_fam, a.cfg.font_family) or
            old_ox != a.cfg.font_offset_x or
            old_oy != a.cfg.font_offset_y or
            @abs(old_sz - want_sz) > 0.01;
        ap.unlock();

        defer if (theme_copy) |tc| a.gpa.free(tc);
        a.font_size = want_sz;
        a.workspace.show_single_tab_bar = (a.cfg.modules.mux.show_tab_bar == .always) or a.broadcast_input;
        a.syncGpuAndFont();
        a.applyOpacity();
        for (a.panes.items) |pane| {
            pane.acquire();
            pane.state.cfg = a.cfg;
            pane.state.font_size = want_sz;
            pane.state.syncModules();
            if (!a.cfg.cursor.blink) pane.state.cursor_on = true;
            pane.unlock();
        }
        if (theme_copy) |tname| {
            if (std.mem.eql(u8, tname, "dark") or std.mem.eql(u8, tname, "light")) {
                const want_dark = std.mem.eql(u8, tname, "dark");
                for (a.panes.items) |pane| {
                    pane.acquire();
                    pane.state.setTheme(want_dark, null);
                    pane.unlock();
                }
            } else {
                var t_arena = std.heap.ArenaAllocator.init(a.gpa);
                defer t_arena.deinit();
                if (config.themes.resolveTheme(t_arena.allocator(), a.sys, tname)) |entry| {
                    a.applyThemeEntry(entry, false);
                }
            }
        }
        if (need_font) a.reloadFont();
        a.relayout();
    }

    fn buildValidatedEditorToml(a: *App, ap: *Pane) ?[]u8 {
        const orig = std.Io.Dir.cwd().readFileAlloc(a.sys.io, a.cfg_path, a.gpa, .limited(4 << 20)) catch |err| switch (err) {
            error.FileNotFound => a.gpa.dupe(u8, config.template_toml) catch return null,
            else => {
                ap.acquire();
                ap.state.editor.setStatus("Cannot read config file", false, true);
                ap.unlock();
                return null;
            },
        };
        defer a.gpa.free(orig);

        ap.acquire();
        const patched = ap.state.editor.renderPatchedToml(a.gpa, orig) catch {
            ap.state.editor.setStatus("Failed to build TOML", false, true);
            ap.unlock();
            return null;
        };
        const dirty = ap.state.editor.dirtyCount();
        ap.unlock();

        var rep = config.validate.checkTomlString(a.gpa, a.cfg_path, patched) catch {
            a.gpa.free(patched);
            return null;
        };
        defer rep.deinit(a.gpa);
        if (!rep.ok()) {
            const d = rep.diagnostics.items[0];
            var msg_buf: [200]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "line {d}: {s}", .{ d.line, d.message }) catch "Validation failed";
            ap.acquire();
            ap.state.editor.setStatus(msg, false, true);
            ap.unlock();
            a.gpa.free(patched);
            return null;
        }
        var msg_buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Valid ({d} changes)", .{dirty}) catch "Valid";
        ap.acquire();
        ap.state.editor.setStatus(msg, true, false);
        ap.unlock();
        return patched;
    }

    fn saveConfigEditor(a: *App) void {
        const ap = a.activePane();
        const patched = a.buildValidatedEditorToml(ap) orelse {
            a.redraw();
            return;
        };
        defer a.gpa.free(patched);
        if (std.fs.path.dirname(a.cfg_path)) |dir| {
            if (dir.len > 0) std.Io.Dir.cwd().createDirPath(a.sys.io, dir) catch {};
        }
        std.Io.Dir.cwd().writeFile(a.sys.io, .{ .sub_path = a.cfg_path, .data = patched }) catch {
            ap.acquire();
            ap.state.editor.setStatus("Failed to write config file", false, true);
            ap.unlock();
            a.redraw();
            return;
        };
        a.cfg_stamp = configStamp(a.sys, a.cfg_path, a.cfg_imports);
        a.checkConfig(true);
        ap.acquire();
        ap.state.editor.setStatus("Saved", true, false);
        ap.state.editor.close();
        ap.state.overlay_gen +%= 1;
        ap.unlock();
        a.editor_saved_cfg = null;
        a.editor_saved_panes.clearRetainingCapacity();
        a.redraw();
    }

    fn revertConfigEditor(a: *App, close_after: bool) void {
        if (a.editor_saved_cfg) |saved| {
            a.cfg = saved;
            a.font_size = a.editor_saved_font_size;
            a.workspace.show_single_tab_bar = (saved.modules.mux.show_tab_bar == .always) or a.broadcast_input;
            a.applyOpacity();
            for (a.panes.items) |pane| {
                pane.acquire();
                for (a.editor_saved_panes.items) |sp| {
                    if (sp.id == pane.id) {
                        pane.state.cfg = sp.cfg;
                        pane.state.font_size = sp.font_size;
                        pane.state.dark_palette = sp.dark_palette;
                        pane.state.light_palette = sp.light_palette;
                        pane.state.term.base_colors = sp.base_colors;
                        pane.state.term.colors = sp.base_colors;
                        pane.state.term.is_dark = sp.is_dark;
                        pane.state.term.palette_gen +%= 1;
                        pane.state.syncModules();
                        break;
                    }
                }
                pane.unlock();
            }
            a.reloadFont();
            a.relayout();
        }
        if (close_after) {
            const ap = a.activePane();
            ap.acquire();
            ap.state.editor.revertAll(a.gpa);
            ap.state.editor.close();
            ap.state.overlay_gen +%= 1;
            ap.unlock();
            a.editor_saved_cfg = null;
            a.editor_saved_panes.clearRetainingCapacity();
            if (a.editor_owned_font_family) |ff| {
                a.gpa.free(ff);
                a.editor_owned_font_family = null;
            }
            if (a.editor_owned_title) |tt| {
                a.gpa.free(tt);
                a.editor_owned_title = null;
            }
        }
        a.redraw();
    }

    fn applyEffects(a: *App, p: *Pane, fx: *appmod.Effects) void {
        if (fx.write_len > 0) a.writeInput(p, fx.writeSlice());
        if (fx.copy) a.copy(p);
        if (fx.copyText()) |txt| a.setClipboard(txt);
        if (fx.copy_last_output) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a.gpa);
            p.acquire();
            const ok = p.state.extractLastOutput(a.gpa, &out) catch false;
            p.unlock();
            if (ok) a.setClipboard(out.items);
        }
        if (fx.confirm_paste_raw or fx.confirm_paste_flat) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a.gpa);
            p.acquire();
            const ok = if (p.state.takePendingPaste(a.gpa, fx.confirm_paste_flat, &out)) true else |_| false;
            p.state.resetToBottom();
            p.unlock();
            if (ok) a.writeInput(p, out.items);
            a.redraw();
        }
        if (fx.toggle_theme) {
            var tfx: appmod.Effects = .{};
            p.acquire();
            p.state.toggleTheme(&tfx);
            p.unlock();
            if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
            a.redraw();
        }
        if (fx.choose_theme_open) {
            var t_arena = std.heap.ArenaAllocator.init(a.gpa);
            defer t_arena.deinit();
            const list = config.themes.listThemes(t_arena.allocator(), a.sys) catch &config.themes.builtins;
            p.acquire();
            p.preview_saved_palette = p.state.term.base_colors;
            p.preview_saved_dark = p.state.term.is_dark;
            p.state.picker.begin(a.gpa, .theme);
            for (list) |t| {
                const hint = if (t.builtin) (if (t.is_dark) "dark" else "light") else (if (t.is_dark) "dark (user)" else "light (user)");
                p.state.picker.addEntry(a.gpa, t.name, t.name, hint);
            }
            p.state.picker.finishOpen(a.gpa, a.cfg.color_scheme);
            p.state.overlay_gen +%= 1;
            p.unlock();
            a.redraw();
        }
        if (fx.themePreview()) |tname| {
            var t_arena = std.heap.ArenaAllocator.init(a.gpa);
            defer t_arena.deinit();
            if (config.themes.resolveTheme(t_arena.allocator(), a.sys, tname)) |entry| {
                a.applyThemeEntry(entry, false);
            }
        }
        if (fx.themeApply()) |tname| {
            var t_arena = std.heap.ArenaAllocator.init(a.gpa);
            defer t_arena.deinit();
            if (config.themes.resolveTheme(t_arena.allocator(), a.sys, tname)) |entry| {
                a.applyThemeEntry(entry, true);
            } else {
                a.revertThemePreview();
            }
        }
        if (fx.theme_revert) a.revertThemePreview();
        if (fx.profile_picker_open) {
            p.acquire();
            p.state.picker.begin(a.gpa, if (fx.profile_picker_window) .profile_window else .profile_tab);
            for (a.cfg.profiles) |prof| {
                const hint = prof.title orelse prof.theme orelse prof.cwd orelse "";
                p.state.picker.addEntry(a.gpa, prof.name, prof.name, hint);
            }
            p.state.picker.finishOpen(a.gpa, null);
            p.state.overlay_gen +%= 1;
            p.unlock();
            a.redraw();
        }
        if (fx.profileLaunch()) |pname| {
            if (a.cfg.findProfile(pname)) |prof| {
                if (fx.profile_launch_window) {
                    var path: [1024]u16 = undefined;
                    const n = c.GetModuleFileNameW(null, &path, path.len);
                    if (n > 0 and n < path.len) {
                        if (std.unicode.utf16LeToUtf8Alloc(a.gpa, path[0..n]) catch null) |own| {
                            defer a.gpa.free(own);
                            const flag = std.fmt.allocPrint(a.gpa, "--profile={s}", .{prof.name}) catch null;
                            defer if (flag) |fl| a.gpa.free(fl);
                            if (flag) |fl| a.launch(&.{ own, fl });
                        }
                    }
                } else {
                    a.newTabWithProfile(prof, null);
                }
            }
        }
        if (fx.reload_config) a.checkConfig(true);
        if (fx.new_tab) a.newTab(null);
        if (fx.close_pane) a.closePane(p, false);
        if (fx.next_tab) {
            a.clearDrags();
            a.workspace.nextTab();
            a.relayout();
        }
        if (fx.prev_tab) {
            a.clearDrags();
            a.workspace.prevTab();
            a.relayout();
        }
        if (fx.split_horizontal) a.splitPane(.horizontal);
        if (fx.split_vertical) a.splitPane(.vertical);
        if (fx.focus_pane) |dir| {
            const vp: mux.Rect = .{ .x = 0, .y = 0, .w = @intCast(a.renderer.gpu.getWidth()), .h = @intCast(a.renderer.gpu.getHeight()) };
            if (a.workspace.focusDir(dir, vp, a.tabBarH(), a.splitGap()) != null) a.redraw();
        }
        if (fx.resize_pane) |dir| {
            if (a.workspace.resizeActivePane(dir, 0.05)) a.relayout();
        }
        if (fx.rename_tab_open) {
            const cur_title = a.workspace.tabs.items[a.workspace.active_tab].title;
            p.acquire();
            p.state.openRenameTab(cur_title);
            p.unlock();
            a.redraw();
        }
        if (fx.rename_tab_commit) {
            a.workspace.renameTab(a.workspace.active_tab, fx.renameTabText()) catch {};
            a.relayout();
        }
        if (fx.toggle_pin_tab) {
            _ = a.workspace.togglePinTab(a.workspace.active_tab);
            a.relayout();
        }
        if (fx.move_tab_delta != 0) {
            if (a.workspace.moveActiveTab(fx.move_tab_delta)) a.redraw();
        }
        if (fx.toggle_pane_zoom) {
            a.workspace.toggleZoom();
            a.relayout();
        }
        if (fx.toggle_broadcast_input) a.setBroadcastInput(!a.broadcast_input);
        if (fx.opacity_delta != 0) {
            a.cfg.opacity = std.math.clamp(a.cfg.opacity + fx.opacity_delta, 0.10, 1.0);
            a.applyOpacity();
            a.redraw();
        }
        if (fx.opacity_reset) {
            a.cfg.opacity = a.cfg.modules.appearance.opacity;
            a.applyOpacity();
            a.redraw();
        }
        if (fx.pipe_last_output) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a.gpa);
            p.acquire();
            const ok = p.state.extractLastOutput(a.gpa, &out) catch false;
            p.unlock();
            if (ok) a.pipeText(out.items);
        }
        if (fx.pipe_scrollback) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a.gpa);
            p.acquire();
            const ok = p.state.extractScrollback(a.gpa, &out) catch false;
            p.unlock();
            if (ok) a.pipeText(out.items);
        }
        if (fx.paste or fx.primary_paste) a.paste(p);
        if (fx.font_size) |sz| a.setFontSize(sz);
        if (fx.fullscreen) a.toggleFullscreen();
        if (fx.maximize) _ = c.ShowWindow(a.hwnd, if (c.IsZoomed(a.hwnd) != 0) c.SW_RESTORE else c.SW_MAXIMIZE);
        if (fx.minimize) _ = c.ShowWindow(a.hwnd, c.SW_MINIMIZE);
        if (fx.new_window) {
            var path: [1024]u16 = undefined;
            const n = c.GetModuleFileNameW(null, &path, path.len);
            if (n > 0 and n < path.len) {
                if (std.unicode.utf16LeToUtf8Alloc(a.gpa, path[0..n]) catch null) |own| {
                    defer a.gpa.free(own);
                    a.launch(&.{own});
                }
            }
        }
        if (fx.save_session) a.saveSession(null) catch {};
        if (fx.restore_session) a.restoreSession(null) catch {};
        if (fx.detach_session) {
            if (a.host) |h| {
                if (h.server_mode) if (a.session_name) |sn| {
                    const name_copy = a.gpa.dupe(u8, sn) catch null;
                    defer if (name_copy) |nc| a.gpa.free(nc);
                    if (name_copy) |nc| h.detachWindow(a, nc) catch {};
                    return;
                };
            }
        }
        if (fx.config_editor_open) a.openConfigEditor();
        if (fx.config_editor_preview) a.previewConfigEditor();
        if (fx.config_editor_validate) {
            if (a.buildValidatedEditorToml(p)) |patched| a.gpa.free(patched);
            a.redraw();
        }
        if (fx.config_editor_save) a.saveConfigEditor();
        if (fx.config_editor_revert) a.revertConfigEditor(true);
        if (fx.quit) {
            a.should_quit = true;
            c.PostQuitMessage(0);
        }
        if (fx.openUrl()) |uri| a.openLink(uri);
        if (fx.openPath()) |fp| a.openPath(fp);
        if (fx.hint_cmd) |hcmd| {
            const arg = fx.hintArg();
            var expanded: std.ArrayList([]const u8) = .empty;
            defer expanded.deinit(a.gpa);
            var used = false;
            for (hcmd) |tok| {
                if (std.mem.eql(u8, tok, "{}")) {
                    expanded.append(a.gpa, arg) catch {};
                    used = true;
                } else {
                    expanded.append(a.gpa, tok) catch {};
                }
            }
            if (!used and arg.len > 0) expanded.append(a.gpa, arg) catch {};
            if (expanded.items.len > 0) a.launch(expanded.items);
        }
        if (fx.command) |argv| a.launch(argv);
        if (fx.redraw) a.redraw();
    }

    fn launch(a: *App, argv: []const []const u8) void {
        const buf = commandLine(a.gpa, argv) catch return;
        defer a.gpa.free(buf);
        var si = std.mem.zeroes(c.STARTUPINFOW);
        si.cb = @sizeOf(c.STARTUPINFOW);
        var pi = std.mem.zeroes(c.PROCESS_INFORMATION);
        if (c.CreateProcessW(null, buf.ptr, null, null, 0, 0, null, null, &si, &pi) == 0) {
            std.log.err("cannot start command, error {d}", .{c.GetLastError()});
            return;
        }
        _ = c.CloseHandle(pi.hThread);
        _ = c.CloseHandle(pi.hProcess);
    }

    fn openLink(a: *App, uri: []const u8) void {
        if (!core.url.isAllowedScheme(uri)) return;
        const w = std.unicode.utf8ToUtf16LeAllocZ(a.gpa, uri) catch return;
        defer a.gpa.free(w);
        _ = c.ShellExecuteW(a.hwnd, L("open"), w.ptr, null, null, c.SW_SHOWNORMAL);
    }

    fn openPath(a: *App, raw: []const u8) void {
        var path = raw;
        if (std.mem.findScalar(u8, path, ':')) |ci| {
            if (ci + 1 < path.len and std.ascii.isDigit(path[ci + 1])) path = path[0..ci];
        }
        const w = std.unicode.utf8ToUtf16LeAllocZ(a.gpa, path) catch return;
        defer a.gpa.free(w);
        _ = c.ShellExecuteW(a.hwnd, L("open"), w.ptr, null, null, c.SW_SHOWNORMAL);
    }

    fn down(vk: c_int) bool {
        return c.GetKeyState(vk) < 0;
    }

    fn heldMods() input.Mods {
        return .{
            .shift = down(c.VK_SHIFT),
            .alt = down(c.VK_MENU),
            .ctrl = down(c.VK_CONTROL),
            .super = down(c.VK_LWIN) or down(c.VK_RWIN),
        };
    }

    fn keyFromVk(vk: u32) ?input.Key {
        return switch (vk) {
            '0'...'9', 'A'...'Z' => .char(@intCast(vk)),
            c.VK_SPACE => .char(' '),
            c.VK_UP => .up,
            c.VK_DOWN => .down,
            c.VK_LEFT => .left,
            c.VK_RIGHT => .right,
            c.VK_HOME => .home,
            c.VK_END => .end,
            c.VK_PRIOR => .page_up,
            c.VK_NEXT => .page_down,
            c.VK_INSERT => .insert,
            c.VK_DELETE => .delete,
            c.VK_RETURN => .enter,
            c.VK_TAB => .tab,
            c.VK_ESCAPE => .escape,
            c.VK_BACK => .backspace,
            c.VK_ADD => .keypad_add,
            c.VK_SUBTRACT => .keypad_subtract,
            c.VK_F1...c.VK_F24 => .function(vk - c.VK_F1 + 1),
            c.VK_OEM_PLUS => .char('='),
            c.VK_OEM_MINUS => .char('-'),
            c.VK_OEM_COMMA => .char(','),
            c.VK_OEM_PERIOD => .char('.'),
            c.VK_OEM_1 => .char(';'),
            c.VK_OEM_2 => .char('/'),
            c.VK_OEM_3 => .char('`'),
            c.VK_OEM_4 => .char('['),
            c.VK_OEM_5 => .char('\\'),
            c.VK_OEM_6 => .char(']'),
            c.VK_OEM_7 => .char('\''),
            else => null,
        };
    }

    fn isModal(p: *const Pane) bool {
        return p.state.search.active or p.state.vi_mode or p.state.palette.active or
            p.state.picker.isActive() or p.state.editor.active or p.state.rename_tab_active or
            p.state.pending_paste_active or p.state.hints_active;
    }

    fn key(a: *App, vk: u32, kind: input.KeyEventKind) bool {
        const k = keyFromVk(vk) orelse return false;
        const mods = heldMods();
        if (mods.alt and vk == c.VK_F4) return false;
        if (kind == .release) {
            const p = a.activePane();
            var fx: appmod.Effects = .{};
            p.acquire();
            p.state.keyEvent(k, null, mods, .release, &fx);
            p.unlock();
            if (fx.write_len > 0) a.applyEffects(p, &fx);
            return false;
        }
        a.last_activity_ms = c.GetTickCount64();
        if (a.cfg.hide_mouse_when_typing and !a.mouse_hidden) {
            a.mouse_hidden = true;
            _ = c.SetCursor(null);
        }
        if (a.log_latency) {
            var q: c.LARGE_INTEGER = undefined;
            _ = c.QueryPerformanceCounter(&q);
            a.last_input_qpc = q.QuadPart;
        }
        const p = a.activePane();
        var fx: appmod.Effects = .{};
        p.acquire();
        p.state.cursor_on = true;
        const modal = isModal(p);
        p.state.keyEvent(k, null, mods, kind, &fx);
        p.unlock();
        if (modal and fx.unhandled) return false;
        if (fx.unhandled) return false;
        a.applyEffects(p, &fx);
        return true;
    }

    fn char(a: *App, unit: u16, alt: bool) void {
        var cp: u21 = unit;
        if (unit >= 0xd800 and unit < 0xdc00) {
            a.high_surrogate = unit;
            return;
        }
        if (unit >= 0xdc00 and unit < 0xe000) {
            if (a.high_surrogate == 0) return;
            cp = 0x10000 + (@as(u21, a.high_surrogate - 0xd800) << 10) + (unit - 0xdc00);
        }
        a.high_surrogate = 0;
        a.last_activity_ms = c.GetTickCount64();
        if (a.cfg.hide_mouse_when_typing and !a.mouse_hidden) {
            a.mouse_hidden = true;
            _ = c.SetCursor(null);
        }
        if (a.log_latency) {
            var q: c.LARGE_INTEGER = undefined;
            _ = c.QueryPerformanceCounter(&q);
            a.last_input_qpc = q.QuadPart;
        }
        const p = a.activePane();
        var fx: appmod.Effects = .{};
        p.acquire();
        p.state.cursor_on = true;
        if (isModal(p)) {
            p.state.keyEvent(.char(cp), cp, heldMods(), .press, &fx);
            p.unlock();
            a.applyEffects(p, &fx);
            return;
        }
        p.state.resetToBottom();
        p.unlock();
        var buf: [5]u8 = undefined;
        buf[0] = 0x1b;
        const n = std.unicode.utf8Encode(cp, buf[1..]) catch return;
        a.writeInput(p, if (alt) buf[0 .. n + 1] else buf[1 .. n + 1]);
        a.redraw();
    }

    fn mouse(a: *App, msg: c.UINT, lp: c.LPARAM) void {
        const v: u32 = @truncate(@as(usize, @bitCast(lp)));
        const x: i32 = @as(i16, @bitCast(@as(u16, @truncate(v))));
        const y: i32 = @as(i16, @bitCast(@as(u16, @truncate(v >> 16))));
        const vp: mux.Rect = .{ .x = 0, .y = 0, .w = @intCast(a.renderer.gpu.getWidth()), .h = @intCast(a.renderer.gpu.getHeight()) };

        if (msg == c.WM_LBUTTONUP and (a.drag_divider != null or a.drag_tab != null or a.drag_scrollbar_pane != null)) {
            _ = c.ReleaseCapture();
            a.clearDrags();
            return;
        }
        if (msg == c.WM_MOUSEMOVE) {
            if (a.mouse_hidden) {
                a.mouse_hidden = false;
                _ = c.SetCursor(LoadCursorW(null, 32513));
            }
            if (a.drag_scrollbar_pane) |spid| {
                if (a.findPane(spid)) |sp| {
                    const single = !a.workspace.tabBarVisible(a.tabBarH()) and a.pane_rects.items.len <= 1;
                    const area: mux.Rect = if (single) vp else sp.rect;
                    sp.acquire();
                    const g = sp.state.term.screen();
                    const hist = g.history();
                    if (rendermod.scrollbarGeom(area.x, area.y, area.w, area.h, a.cfg.modules.scrollbar.width, hist, g.lines, sp.state.offset, sp.state.term.alt_active, a.cfg.modules.scrollbar.auto_hide, a.cfg.modules.scrollbar.min_thumb_px)) |geom| {
                        sp.state.offset = rendermod.scrollbarOffsetForY(geom, y, hist);
                    }
                    sp.unlock();
                    a.redraw();
                }
                return;
            }
            if (a.drag_divider) |hit| {
                if (mux.Workspace.dragDivider(hit, x, y, a.splitGap())) a.relayout();
                return;
            }
            if (a.drag_tab) |from| {
                if (a.workspace.tabIndexAt(x, vp)) |target| {
                    if (target != from) {
                        a.drag_tab = a.workspace.moveTab(from, target);
                        a.redraw();
                    }
                }
                return;
            }
        }

        if (msg == c.WM_LBUTTONDOWN) {
            const ep = a.activePane();
            ep.acquire();
            if (ep.state.editor.active) {
                var efx: appmod.Effects = .{};
                ep.state.handleEditorMouse(x, y, 0, 0, vp.w, vp.h, a.font.cell_w, a.font.cell_h, &efx);
                ep.unlock();
                a.applyEffects(ep, &efx);
                return;
            }
            ep.unlock();

            if (a.cfg.modules.scrollbar.enabled) {
                const sp = a.paneAt(x, y) orelse a.activePane();
                const single = !a.workspace.tabBarVisible(a.tabBarH()) and a.pane_rects.items.len <= 1;
                const area: mux.Rect = if (single) vp else sp.rect;
                sp.acquire();
                const g = sp.state.term.screen();
                const hist = g.history();
                const hit_sb = rendermod.scrollbarGeom(area.x, area.y, area.w, area.h, a.cfg.modules.scrollbar.width, hist, g.lines, sp.state.offset, sp.state.term.alt_active, a.cfg.modules.scrollbar.auto_hide, a.cfg.modules.scrollbar.min_thumb_px);
                if (hit_sb) |geom| {
                    if (geom.track.contains(x, y)) {
                        sp.state.offset = rendermod.scrollbarOffsetForY(geom, y, hist);
                        sp.unlock();
                        a.drag_scrollbar_pane = sp.id;
                        _ = c.SetCapture(a.hwnd);
                        a.redraw();
                        return;
                    }
                }
                sp.unlock();
            }

            if (a.cfg.modules.mux.enabled and a.cfg.modules.mux.splits) {
                if (a.workspace.hitTestDivider(x, y, vp, a.tabBarH(), a.splitGap(), @max(4, a.scaled(4)))) |hit| {
                    a.drag_divider = hit;
                    _ = c.SetCapture(a.hwnd);
                    return;
                }
            }
            const click_time: u32 = @bitCast(c.GetMessageTime());
            switch (a.workspace.hitTest(x, y, vp, a.tabBarH(), a.splitGap())) {
                .tab => |ti| {
                    const is_double = a.last_tab_click_idx == ti and (click_time -% a.last_tab_click_ms) < c.GetDoubleClickTime();
                    a.workspace.selectTab(ti);
                    if (is_double) {
                        a.last_tab_click_idx = null;
                        a.drag_tab = null;
                        const ap = a.activePane();
                        const cur_title = a.workspace.tabs.items[ti].title;
                        ap.acquire();
                        ap.state.openRenameTab(cur_title);
                        ap.unlock();
                        a.relayout();
                    } else {
                        a.last_tab_click_idx = ti;
                        a.last_tab_click_ms = click_time;
                        a.drag_tab = ti;
                        _ = c.SetCapture(a.hwnd);
                        a.relayout();
                    }
                    return;
                },
                .pane => |pid| {
                    if (pid != a.workspace.activePane()) {
                        _ = a.workspace.focusPane(pid);
                        a.redraw();
                    }
                },
                .none => {},
            }
        }

        const p = a.activePane();
        const at = p.cellAt(&a.font, x, y);
        var kind: appmod.MouseEventKind = .motion;
        var button: u8 = 3;
        switch (msg) {
            c.WM_LBUTTONDOWN, c.WM_MBUTTONDOWN, c.WM_RBUTTONDOWN => {
                button = if (msg == c.WM_LBUTTONDOWN) 0 else if (msg == c.WM_MBUTTONDOWN) 1 else 2;
                kind = .press;
                _ = c.SetCapture(a.hwnd);
            },
            c.WM_LBUTTONUP, c.WM_MBUTTONUP, c.WM_RBUTTONUP => {
                button = if (msg == c.WM_LBUTTONUP) 0 else if (msg == c.WM_MBUTTONUP) 1 else 2;
                kind = .release;
                _ = c.ReleaseCapture();
            },
            else => {},
        }
        var fx: appmod.Effects = .{};
        p.acquire();
        p.state.mouseEvent(kind, button, at[0], at[1], x - p.rect.x, y - p.rect.y, @intCast(@max(1, p.rect.h)), @intCast(@as(u32, @bitCast(c.GetMessageTime()))), @intCast(c.GetDoubleClickTime()), heldMods(), &fx);
        p.unlock();
        a.applyEffects(p, &fx);
    }

    fn wheelMoved(a: *App, delta: i32, lp: c.LPARAM) void {
        const v: u32 = @truncate(@as(usize, @bitCast(lp)));
        var pt: c.POINT = .{ .x = @as(i16, @bitCast(@as(u16, @truncate(v)))), .y = @as(i16, @bitCast(@as(u16, @truncate(v >> 16)))) };
        _ = c.ScreenToClient(a.hwnd, &pt);
        const p = a.paneAt(pt.x, pt.y) orelse a.activePane();

        const shift = down(c.VK_SHIFT);
        p.acquire();
        const tracked = p.state.term.modes.mouse != .off and !shift;
        a.wheel += delta * if (tracked) 1 else p.state.cfg.scroll_multiplier;
        const n = @divTrunc(a.wheel, c.WHEEL_DELTA);
        a.wheel -= n * c.WHEEL_DELTA;
        if (n == 0) {
            p.unlock();
            return;
        }
        var fx: appmod.Effects = .{};
        if (p.state.editor.active) {
            p.state.handleEditorWheel(n, 10, &fx);
            p.unlock();
            a.applyEffects(p, &fx);
            return;
        }
        const at = p.cellAt(&a.font, pt.x, pt.y);
        p.state.wheelEvent(n, at[0], at[1], heldMods(), &fx);
        p.unlock();
        a.applyEffects(p, &fx);
    }

    fn dropFiles(a: *App, hdrop: c.HDROP) void {
        defer c.DragFinish(hdrop);
        const count = c.DragQueryFileW(hdrop, 0xFFFFFFFF, null, 0);
        if (count == 0) return;

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(a.gpa);
        var wbuf: [4096]u16 = undefined;
        for (0..count) |idx| {
            const n = c.DragQueryFileW(hdrop, @intCast(idx), &wbuf, wbuf.len);
            if (n == 0) continue;
            const path = std.unicode.utf16LeToUtf8Alloc(a.gpa, wbuf[0..n]) catch continue;
            defer a.gpa.free(path);
            if (payload.items.len > 0) payload.append(a.gpa, ' ') catch continue;
            if (std.mem.findAny(u8, path, " \t\"") != null) {
                payload.append(a.gpa, '"') catch continue;
                payload.appendSlice(a.gpa, path) catch continue;
                payload.append(a.gpa, '"') catch continue;
            } else {
                payload.appendSlice(a.gpa, path) catch continue;
            }
        }
        if (payload.items.len == 0) return;
        const ap = a.activePane();
        ap.acquire();
        const bracketed = ap.state.term.modes.bracketed_paste;
        ap.state.resetToBottom();
        ap.unlock();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a.gpa);
        appmod.State.formatPaste(a.gpa, payload.items, bracketed, &out) catch return;
        a.writeInput(ap, out.items);
        a.redraw();
    }

    fn setFontSize(a: *App, size: f32) void {
        a.font_size = std.math.clamp(size, 4, 200);
        a.reloadFont();
        a.relayout();
    }

    fn configStamp(sys: config.System, cfg_path: []const u8, imports: []const []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        const main_m: i96 = config.modified(sys, cfg_path) orelse 0;
        h.update(std.mem.asBytes(&main_m));
        for (imports) |imp| {
            const m: i96 = config.modified(sys, imp) orelse 0;
            h.update(imp);
            h.update(std.mem.asBytes(&m));
        }
        return h.final();
    }

    fn checkConfig(a: *App, force: bool) void {
        if (!force and !a.cfg.live_reload) return;
        const stamp = configStamp(a.sys, a.cfg_path, a.cfg_imports);
        if (!force and stamp == a.cfg_stamp) return;
        var arena = std.heap.ArenaAllocator.init(a.gpa);
        const loaded = config.loadWithImports(arena.allocator(), a.sys, a.cfg_path) catch {
            a.cfg_stamp = stamp;
            arena.deinit();
            return;
        };
        const cfg = loaded.cfg;
        a.cfg_imports = loaded.imports;
        a.cfg_stamp = configStamp(a.sys, a.cfg_path, loaded.imports);
        const old = a.cfg_arena;
        const old_theme_mode = a.cfg.modules.theme.mode;
        const size_changed = cfg.font_size != a.cfg.font_size;
        a.cfg = cfg;
        a.cfg_arena = arena;
        if (size_changed) a.font_size = cfg.font_size;
        a.workspace.show_single_tab_bar = (cfg.modules.mux.show_tab_bar == .always) or a.broadcast_input;
        for (a.panes.items) |p| {
            var tfx: appmod.Effects = .{};
            p.acquire();
            p.state.cfg = cfg;
            if (size_changed) p.state.font_size = cfg.font_size;
            p.state.dark_palette = cfg.colors;
            p.state.light_palette = cfg.colors_light orelse core.palette.lightDefault();
            p.state.syncModules();
            const want_dark = if (cfg.modules.theme.mode == .auto)
                detectWindowsDarkTheme()
            else if (cfg.modules.theme.mode != old_theme_mode)
                cfg.modules.theme.mode != .light
            else
                p.state.term.is_dark;
            p.state.setTheme(want_dark, &tfx);
            if (!cfg.cursor.blink) p.state.cursor_on = true;
            p.unlock();
            if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
        }
        if (cfg.modules.theme.mode == .auto) applyDwmDarkMode(a.hwnd, detectWindowsDarkTheme());
        a.syncGpuAndFont();
        a.applyOpacity();
        a.reloadFont();
        old.deinit();
        _ = c.SetTimer(a.hwnd, 1, cfg.blink_interval, null);
        a.relayout();
    }

    fn toggleFullscreen(a: *App) void {
        const style = c.GetWindowLongPtrW(a.hwnd, c.GWL_STYLE);
        const frame: c.LONG_PTR = c.WS_OVERLAPPEDWINDOW;
        if (!a.fullscreen) {
            a.restore.length = @sizeOf(c.WINDOWPLACEMENT);
            var mi = std.mem.zeroes(c.MONITORINFO);
            mi.cbSize = @sizeOf(c.MONITORINFO);
            _ = c.GetWindowPlacement(a.hwnd, &a.restore);
            _ = c.GetMonitorInfoW(c.MonitorFromWindow(a.hwnd, c.MONITOR_DEFAULTTONEAREST), &mi);
            _ = c.SetWindowLongPtrW(a.hwnd, c.GWL_STYLE, style & ~frame);
            const m = mi.rcMonitor;
            _ = c.SetWindowPos(a.hwnd, null, m.left, m.top, m.right - m.left, m.bottom - m.top, c.SWP_NOZORDER | c.SWP_FRAMECHANGED);
        } else {
            _ = c.SetWindowLongPtrW(a.hwnd, c.GWL_STYLE, style | frame);
            _ = c.SetWindowPlacement(a.hwnd, &a.restore);
            _ = c.SetWindowPos(a.hwnd, null, 0, 0, 0, 0, c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_FRAMECHANGED);
        }
        a.fullscreen = !a.fullscreen;
    }

    fn resized(a: *App, w: u32, h: u32) void {
        if (w == 0 or h == 0) return;
        a.renderer.gpu.resize(w, h) catch |e| {
            std.log.err("resize: {t}", .{e});
            return;
        };
        a.relayout();
        a.render();
    }

    fn reloadFont(a: *App) void {
        const cfg = a.cfg;
        const f = Font.initWithOptions(
            a.gpa,
            cfg.font_family,
            cfg.font_bold,
            cfg.font_italic,
            cfg.font_bold_italic,
            fontPixels(a.font_size, a.dpi),
            cfg.font_offset_x,
            cfg.font_offset_y,
            fontOptions(cfg),
        ) catch return;
        a.font.deinit();
        a.font = f;
        a.font.ligatures = cfg.ligatures and cfg.modules.ligatures.enabled;
        a.font.color_emoji = cfg.modules.color_emoji.enabled;
        a.renderer.clearAtlas();
    }

    fn message(a: *App, msg: c.UINT, wp: c.WPARAM, lp: c.LPARAM) ?c.LRESULT {
        switch (msg) {
            c.WM_SIZE => {
                const v: usize = @bitCast(lp);
                a.resized(@intCast(v & 0xffff), @intCast(v >> 16 & 0xffff));
            },
            c.WM_PAINT => {
                _ = c.ValidateRect(a.hwnd, null);
                a.render();
            },
            c.WM_ERASEBKGND => return 1,
            c.WM_SETCURSOR => if ((@as(usize, @bitCast(lp)) & 0xffff) == c.HTCLIENT) {
                if (a.mouse_hidden) {
                    _ = c.SetCursor(null);
                    return 1;
                }
                var pt: c.POINT = undefined;
                var cur_id: usize = 32513; // IDC_IBEAM
                if (c.GetCursorPos(&pt) != 0 and c.ScreenToClient(a.hwnd, &pt) != 0) {
                    const vp: mux.Rect = .{ .x = 0, .y = 0, .w = @intCast(a.renderer.gpu.getWidth()), .h = @intCast(a.renderer.gpu.getHeight()) };
                    if (a.cfg.modules.mux.enabled and a.cfg.modules.mux.splits) {
                        if (a.workspace.hitTestDivider(pt.x, pt.y, vp, a.tabBarH(), a.splitGap(), @max(4, a.scaled(4)))) |hit| {
                            cur_id = if (hit.dir == .horizontal) 32644 else 32645; // IDC_SIZEWE / IDC_SIZENS
                            _ = c.SetCursor(LoadCursorW(null, cur_id));
                            return 1;
                        }
                    }
                }
                if (a.panes.items.len > 0) {
                    const p = a.activePane();
                    p.acquire();
                    const over_url = p.state.hovered_url != null;
                    p.unlock();
                    if (over_url) cur_id = 32649; // IDC_HAND
                }
                _ = c.SetCursor(LoadCursorW(null, cur_id));
                return 1;
            } else return null,
            c.WM_CHAR => a.char(@truncate(wp), false),
            c.WM_SYSCHAR => if (wp == ' ') return null else a.char(@truncate(wp), true),
            c.WM_IME_STARTCOMPOSITION => {
                if (a.cfg.modules.ime.enabled) a.updateImePos();
                return null;
            },
            c.WM_IME_COMPOSITION => {
                if (a.cfg.modules.ime.enabled) a.handleImeComposition(lp);
                return null;
            },
            c.WM_IME_ENDCOMPOSITION => {
                a.ime_preedit.clearRetainingCapacity();
                a.redraw();
                return null;
            },
            c.WM_SETTINGCHANGE => a.applyAutoThemeIfNeeded(),
            c.WM_DROPFILES => a.dropFiles(@ptrFromInt(@as(usize, @bitCast(wp)))),
            c.WM_MOUSEWHEEL => a.wheelMoved(@as(i16, @bitCast(@as(u16, @truncate(wp >> 16)))), lp),
            c.WM_MOUSEMOVE,
            c.WM_LBUTTONDOWN,
            c.WM_LBUTTONUP,
            c.WM_MBUTTONDOWN,
            c.WM_MBUTTONUP,
            c.WM_RBUTTONDOWN,
            c.WM_RBUTTONUP,
            => a.mouse(msg, lp),
            c.WM_SETFOCUS, c.WM_KILLFOCUS => {
                a.focused = msg == c.WM_SETFOCUS;
                for (a.panes.items) |p| {
                    p.acquire();
                    p.state.focused = a.focused;
                    const wanted = p.state.term.modes.focus;
                    p.unlock();
                    if (wanted) p.pty.write(if (a.focused) "\x1b[I" else "\x1b[O");
                }
                a.redraw();
            },
            c.WM_TIMER => {
                a.checkConfig(false);
                const now_ms = c.GetTickCount64();
                const timeout_ms: u64 = @as(u64, a.cfg.blink_timeout_sec) * 1000;
                const timed_out = timeout_ms > 0 and now_ms > a.last_activity_ms and (now_ms - a.last_activity_ms) >= timeout_ms;
                for (a.panes.items) |p| {
                    p.acquire();
                    p.state.cursor_on = if (timed_out) true else !p.state.cursor_on;
                    p.unlock();
                }
                a.redraw();
            },
            c.WM_DPICHANGED => {
                a.dpi = @intCast(wp & 0xffff);
                a.reloadFont();
                const r: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                _ = c.SetWindowPos(a.hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, c.SWP_NOZORDER | c.SWP_NOACTIVATE);
            },
            c.WM_CLOSE => {
                if (appmod.session.shouldAutosave(a.cfg.save_session, a.runs_command, a.panes.items.len)) {
                    a.saveSession(null) catch {};
                }
                a.should_quit = true;
            },
            c.WM_DESTROY => {},
            else => return null,
        }
        return 0;
    }

    fn run(a: *App) void {
        while (true) {
            if (a.should_quit or a.reapClosedPanes()) return;
            var msg: c.MSG = undefined;
            while (c.PeekMessageW(&msg, null, 0, 0, c.PM_REMOVE) != 0) {
                if (msg.message == c.WM_QUIT) return;
                const is_key = msg.message == c.WM_KEYDOWN or msg.message == c.WM_SYSKEYDOWN;
                if (is_key) {
                    const kind: input.KeyEventKind = if ((@as(usize, @bitCast(msg.lParam)) & (1 << 30)) != 0) .repeat else .press;
                    if (a.key(@intCast(msg.wParam), kind)) continue;
                } else if (msg.message == c.WM_KEYUP or msg.message == c.WM_SYSKEYUP) {
                    _ = a.key(@intCast(msg.wParam), .release);
                }
                _ = c.TranslateMessage(&msg);
                _ = c.DispatchMessageW(&msg);
            }
            if (a.should_quit or a.reapClosedPanes()) return;
            if (a.dirty.load(.acquire) and c.IsIconic(a.hwnd) == 0) {
                a.render();
                continue;
            }
            var handles: [63]c.HANDLE = undefined;
            var count: u32 = 0;
            handles[count] = a.wake;
            count += 1;
            var truncated = false;
            for (a.panes.items) |p| {
                if (p.pty.process != null) {
                    if (count < handles.len) {
                        handles[count] = p.pty.process;
                        count += 1;
                    } else {
                        truncated = true;
                        break;
                    }
                }
            }
            const timeout: c.DWORD = if (truncated) 100 else c.INFINITE;
            _ = c.MsgWaitForMultipleObjectsEx(count, &handles, timeout, c.QS_ALLINPUT, c.MWMO_INPUTAVAILABLE);
        }
    }
};

const DetachedSession = struct {
    name: []u8,
    app: *App,
};

const Host = struct {
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    sys: config.System,
    cfg_path: []const u8,
    instance: c.HINSTANCE,
    class_name: [*:0]const u16,
    icon_sm: c.HICON = null,
    wake: c.HANDLE,
    qpc_freq: i64,
    server_mode: bool = false,
    quit_requested: bool = false,
    log_latency: bool = false,
    default_renderer: ?config.RendererMode = null,
    default_theme: ?config.Theme = null,
    default_shell: ?[]const u8 = null,
    default_opacity: ?f32 = null,
    default_opacity_cells: bool = false,
    default_blur: bool = false,
    pipe_server: ?*win_server.PipeServer = null,
    pipe_name: ?[]u8 = null,
    windows: std.ArrayList(*App) = .empty,
    detached: std.ArrayList(DetachedSession) = .empty,
    class_registered: bool = false,

    fn deinit(h: *Host) void {
        if (h.pipe_server) |ps| {
            ps.deinit();
            h.pipe_server = null;
        }
        while (h.windows.items.len > 0) {
            const a = h.windows.pop().?;
            destroyWindowApp(a, 0);
        }
        h.windows.deinit(h.gpa);
        for (h.detached.items) |ds| {
            h.gpa.free(ds.name);
            destroyWindowApp(ds.app, 0);
        }
        h.detached.deinit(h.gpa);
        if (h.pipe_name) |pn| h.gpa.free(pn);
        if (h.wake != null) _ = c.CloseHandle(h.wake);
    }

    fn destroyWindowApp(a: *App, exit_code: i32) void {
        if (a.hwnd != null) {
            _ = c.SetWindowLongPtrW(a.hwnd, GWLP_USERDATA_IDX, 0);
        }
        for (a.panes.items) |p| p.destroy();
        a.panes.deinit(a.gpa);
        a.workspace.deinit();
        a.pane_rects.deinit(a.gpa);
        a.tab_infos.deinit(a.gpa);
        a.draw_images.deinit(a.gpa);
        a.ime_preedit.deinit(a.gpa);
        a.editor_saved_panes.deinit(a.gpa);
        if (a.editor_owned_font_family) |s| a.gpa.free(s);
        if (a.editor_owned_title) |s| a.gpa.free(s);
        if (a.session_name) |s| a.gpa.free(s);
        if (a.client_pipe) |hp| {
            win_server.sendExit(hp, exit_code);
            a.client_pipe = null;
        }
        a.notifier.deinit();
        a.taskbar.deinit();
        a.renderer.gpu.deinit();
        if (a.hwnd != null) {
            _ = c.DestroyWindow(a.hwnd);
            a.hwnd = null;
        }
        a.font.deinit();
        a.cfg_arena.deinit();
        a.gpa.destroy(a);
    }

    const CreateOpts = struct {
        cfg_override: ?[]const u8 = null,
        profile_name: ?[]const u8 = null,
        shell_override: ?[]const u8 = null,
        cwd_override: ?[]const u8 = null,
        cols_override: ?usize = null,
        lines_override: ?usize = null,
        history_override: ?usize = null,
        theme_override: ?config.Theme = null,
        renderer_override: ?config.RendererMode = null,
        opacity_override: ?f32 = null,
        opacity_cells_override: bool = false,
        blur_override: bool = false,
        restore_session: bool = false,
        session_override: ?[]const u8 = null,
        open_editor: bool = false,
        argv: []const []const u8 = &.{},
        extra_env: []const [2][]const u8 = &.{},
        client_pipe: ?c.HANDLE = null,
        session_name: ?[]const u8 = null,
    };

    fn createWindow(h: *Host, opts: CreateOpts) !*App {
        var arena = std.heap.ArenaAllocator.init(h.gpa);
        var arena_owned = true;
        errdefer if (arena_owned) arena.deinit();
        const cfg_path = try arena.allocator().dupe(u8, opts.cfg_override orelse h.cfg_path);
        const session_ov: ?[]const u8 = if (opts.session_override) |so| try arena.allocator().dupe(u8, so) else null;
        const loaded = config.loadOrDefaultWithImports(arena.allocator(), h.sys, cfg_path);
        var cfg = loaded.cfg;
        if (opts.shell_override orelse h.default_shell) |sh| {
            const sh_slice = try arena.allocator().alloc([]const u8, 1);
            sh_slice[0] = try arena.allocator().dupe(u8, sh);
            cfg.shell = sh_slice;
            cfg.shell_explicit = true;
        }
        if (opts.cols_override) |co| cfg.cols = co;
        if (opts.lines_override) |li| cfg.lines = li;
        if (opts.history_override) |hi| cfg.history = hi;
        if (opts.theme_override orelse h.default_theme) |t| {
            cfg.theme = t;
            cfg.modules.theme.mode = t;
        }
        if (opts.renderer_override orelse h.default_renderer) |rm| {
            cfg.renderer = rm;
            cfg.modules.renderer.backend = rm;
        }
        if (opts.opacity_override orelse h.default_opacity) |o| {
            cfg.opacity = o;
            cfg.modules.appearance.enabled = true;
            cfg.modules.appearance.opacity = o;
        }
        if (opts.opacity_cells_override or h.default_opacity_cells) {
            cfg.opacity_cells = true;
            cfg.modules.appearance.enabled = true;
            cfg.modules.appearance.opacity_cells = true;
        }
        if (opts.blur_override or h.default_blur) {
            cfg.blur = true;
            cfg.modules.appearance.enabled = true;
            cfg.modules.appearance.blur = true;
        }
        if (opts.cwd_override) |wd| cfg.cwd = try arena.allocator().dupe(u8, wd);

        const selected_prof: ?*const config.Profile = if (opts.profile_name) |pn| cfg.findProfile(pn) else null;
        const has_command = opts.argv.len > 0;
        const init_title = if (selected_prof) |pr| (pr.title orelse cfg.title) else cfg.title;
        const init_font_size = if (selected_prof) |pr| (pr.font_size orelse cfg.font_size) else cfg.font_size;
        const init_font_family = if (selected_prof) |pr| (pr.font_family orelse cfg.font_family) else cfg.font_family;

        const title_w = try std.unicode.utf8ToUtf16LeAllocZ(h.gpa, init_title);
        defer h.gpa.free(title_w);
        const style: c.DWORD = if (cfg.decorations == .none)
            @intCast(c.WS_POPUP | c.WS_THICKFRAME | c.WS_MINIMIZEBOX | c.WS_MAXIMIZEBOX)
        else
            @intCast(c.WS_OVERLAPPEDWINDOW);
        const hwnd = c.CreateWindowExW(0, h.class_name, title_w.ptr, style, c.CW_USEDEFAULT, c.CW_USEDEFAULT, 800, 600, null, null, h.instance, null);
        if (hwnd == null) return error.CreateWindow;
        var hwnd_owned = true;
        errdefer if (hwnd_owned) {
            _ = c.DestroyWindow(hwnd);
        };
        c.DragAcceptFiles(hwnd, 1);

        var init_dark = cfg.modules.theme.mode != .light;
        if (cfg.modules.theme.mode == .auto) init_dark = detectWindowsDarkTheme();
        applyDwmDarkMode(hwnd, init_dark);
        if (cfg.modules.appearance.enabled and (cfg.blur or cfg.opacity < 1.0)) {
            var backdrop: c_int = if (cfg.blur) 3 else 2;
            _ = c.DwmSetWindowAttribute(hwnd, 38, &backdrop, @sizeOf(c_int));
        }

        const dpi = c.GetDpiForWindow(hwnd);
        const font = try Font.initWithOptions(
            h.gpa,
            init_font_family,
            cfg.font_bold,
            cfg.font_italic,
            cfg.font_bold_italic,
            fontPixels(init_font_size, dpi),
            cfg.font_offset_x,
            cfg.font_offset_y,
            fontOptions(cfg),
        );
        var font_owned = true;
        errdefer if (font_owned) {
            var mf = font;
            mf.deinit();
        };
        const pad_x = @divTrunc(cfg.pad_x * @as(i32, @intCast(dpi)), 96) * 2;
        const pad_y = @divTrunc(cfg.pad_y * @as(i32, @intCast(dpi)), 96) * 2;
        var rect: c.RECT = .{
            .left = 0,
            .top = 0,
            .right = @as(i32, @intCast(cfg.cols * font.cell_w)) + pad_x,
            .bottom = @as(i32, @intCast(cfg.lines * font.cell_h)) + pad_y,
        };
        const width: u32 = @intCast(rect.right);
        const height: u32 = @intCast(rect.bottom);
        _ = c.AdjustWindowRectExForDpi(&rect, style, 0, 0, dpi);
        _ = c.SetWindowPos(hwnd, null, 0, 0, rect.right - rect.left, rect.bottom - rect.top, c.SWP_NOMOVE | c.SWP_NOZORDER);

        const a = try h.gpa.create(App);
        var app_owned_by_destroy = false;
        errdefer if (!app_owned_by_destroy) h.gpa.destroy(a);
        const gpu = try Gpu.init(h.gpa, cfg.renderer, hwnd, width, height);
        const ws = blk: {
            var g = gpu;
            break :blk mux.Workspace.init(h.gpa, 1) catch |err| {
                g.deinit();
                return err;
            };
        };

        arena_owned = false;
        hwnd_owned = false;
        font_owned = false;
        a.* = .{
            .gpa = h.gpa,
            .env = h.env,
            .cfg = cfg,
            .cfg_arena = arena,
            .cfg_path = cfg_path,
            .cfg_imports = loaded.imports,
            .cfg_stamp = App.configStamp(h.sys, cfg_path, loaded.imports),
            .sys = h.sys,
            .hwnd = hwnd,
            .host = h,
            .client_pipe = opts.client_pipe,
            .session_name = if (opts.session_name) |sn| h.gpa.dupe(u8, sn) catch |err| {
                var mws = ws;
                mws.deinit();
                var mg = gpu;
                mg.deinit();
                _ = c.DestroyWindow(hwnd);
                var mf = font;
                mf.deinit();
                arena.deinit();
                return err;
            } else null,
            .listen_pipe = if (h.pipe_name) |pn| pn else null,
            .icon_sm = h.icon_sm,
            .taskbar = shell_ui.TaskbarProgress.init(),
            .notifier = shell_ui.Notifier.init(hwnd, h.icon_sm),
            .font = font,
            .font_size = init_font_size,
            .renderer = .{ .gpa = h.gpa, .gpu = gpu },
            .workspace = ws,
            .runs_command = has_command,
            .session_path_override = session_ov,
            .last_activity_ms = c.GetTickCount64(),
            .log_latency = h.log_latency,
            .qpc_freq = h.qpc_freq,
            .wake = h.wake,
            .dpi = dpi,
        };
        app_owned_by_destroy = true;
        errdefer {
            // Do not send exit reply on client_pipe here; caller handles error reply.
            a.client_pipe = null;
            destroyWindowApp(a, 1);
        }
        a.workspace.show_single_tab_bar = (cfg.modules.mux.show_tab_bar == .always);
        a.syncGpuAndFont();

        var env_list: std.ArrayList([2][]const u8) = .empty;
        defer env_list.deinit(h.gpa);
        if (selected_prof) |pr| for (pr.env) |e| try env_list.append(h.gpa, e);
        for (opts.extra_env) |e| try env_list.append(h.gpa, e);

        const command = if (has_command) opts.argv else if (selected_prof) |pr| (pr.shell orelse cfg.shell) else cfg.shell;
        const init_cwd = if (selected_prof) |pr| (pr.cwd orelse cfg.cwd) else cfg.cwd;
        const first = try a.spawnPane(command, init_cwd, env_list.items, cfg.cols, cfg.lines);
        if (cfg.modules.theme.mode == .auto) {
            first.state.setTheme(init_dark, null);
        }
        a.workspace.tabs.items[0].root.leaf = first.id;
        a.workspace.tabs.items[0].active_pane = first.id;
        if (selected_prof) |pr| a.applyProfileToPane(first, pr, 0);

        _ = c.SetWindowLongPtrW(hwnd, GWLP_USERDATA_IDX, @intCast(@intFromPtr(a)));
        a.applyOpacity();
        a.relayout();
        if (appmod.session.shouldRestore(opts.restore_session, cfg.save_session, has_command)) {
            a.restoreSession(opts.session_override) catch {};
        }
        if (opts.open_editor) a.openConfigEditor();
        _ = c.ShowWindow(hwnd, if (cfg.start_maximized) c.SW_MAXIMIZE else c.SW_SHOWDEFAULT);
        if (cfg.start_fullscreen) a.toggleFullscreen();
        _ = c.SetTimer(hwnd, 1, cfg.blink_interval, null);
        try h.windows.append(h.gpa, a);
        return a;
    }

    fn detachWindow(h: *Host, a: *App, name: []const u8) !void {
        for (h.detached.items) |ds| {
            if (std.mem.eql(u8, ds.name, name)) return error.SessionExists;
        }
        const idx = for (h.windows.items, 0..) |w, i| {
            if (w == a) break i;
        } else return error.NotFound;
        _ = h.windows.swapRemove(idx);
        if (a.session_name) |old| h.gpa.free(old);
        a.session_name = try h.gpa.dupe(u8, name);
        if (a.client_pipe) |hp| {
            win_server.sendExit(hp, 0);
            a.client_pipe = null;
        }
        _ = c.ShowWindow(a.hwnd, c.SW_HIDE);
        try h.detached.append(h.gpa, .{ .name = try h.gpa.dupe(u8, name), .app = a });
    }

    fn attachOrCreate(h: *Host, name: []const u8, cwd: ?[]const u8, argv: []const []const u8, extra_env: []const [2][]const u8, client_pipe: ?c.HANDLE) !*App {
        for (h.detached.items, 0..) |ds, i| {
            if (std.mem.eql(u8, ds.name, name)) {
                const a = ds.app;
                h.gpa.free(ds.name);
                _ = h.detached.swapRemove(i);
                if (a.client_pipe) |old| win_server.sendExit(old, 0);
                a.client_pipe = client_pipe;
                try h.windows.append(h.gpa, a);
                _ = c.ShowWindow(a.hwnd, c.SW_SHOW);
                _ = c.SetForegroundWindow(a.hwnd);
                a.redraw();
                return a;
            }
        }
        for (h.windows.items) |w| {
            if (w.session_name) |sn| if (std.mem.eql(u8, sn, name)) {
                if (w.client_pipe) |old| win_server.sendExit(old, 0);
                w.client_pipe = client_pipe;
                _ = c.ShowWindow(w.hwnd, c.SW_SHOW);
                _ = c.SetForegroundWindow(w.hwnd);
                w.redraw();
                return w;
            };
        }
        return h.createWindow(.{
            .session_name = name,
            .cwd_override = cwd,
            .argv = argv,
            .extra_env = extra_env,
            .client_pipe = client_pipe,
        });
    }

    fn parseEnvPairs(gpa: std.mem.Allocator, raw: []const []const u8) !std.ArrayList([2][]const u8) {
        var out: std.ArrayList([2][]const u8) = .empty;
        for (raw) |kv| {
            const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
            try out.append(gpa, .{ kv[0..eq], kv[eq + 1 ..] });
        }
        return out;
    }

    fn handlePending(h: *Host, pr: win_server.PendingRequest) void {
        var req = pr.req;
        defer req.deinit(h.gpa);
        switch (req) {
            .spawn => |sp| {
                var argv_list: std.ArrayList([]const u8) = .empty;
                defer argv_list.deinit(h.gpa);
                for (sp.argv) |s| argv_list.append(h.gpa, s) catch {};
                var env_pairs = parseEnvPairs(h.gpa, sp.env) catch std.ArrayList([2][]const u8).empty;
                defer env_pairs.deinit(h.gpa);
                _ = h.createWindow(.{
                    .profile_name = sp.profile,
                    .cwd_override = sp.cwd,
                    .argv = argv_list.items,
                    .extra_env = env_pairs.items,
                    .client_pipe = pr.handle,
                }) catch {
                    win_server.sendExit(pr.handle, 1);
                    return;
                };
            },
            .attach => |at| {
                if (!win_server.isValidSessionName(at.name)) {
                    win_server.sendExit(pr.handle, 1);
                    return;
                }
                var argv_list: std.ArrayList([]const u8) = .empty;
                defer argv_list.deinit(h.gpa);
                for (at.argv) |s| argv_list.append(h.gpa, s) catch {};
                var env_pairs = parseEnvPairs(h.gpa, at.env) catch std.ArrayList([2][]const u8).empty;
                defer env_pairs.deinit(h.gpa);
                _ = h.attachOrCreate(at.name, at.cwd, argv_list.items, env_pairs.items, pr.handle) catch {
                    win_server.sendExit(pr.handle, 1);
                    return;
                };
            },
            .msg => |m| h.handleMsg(pr.handle, m.argv),
        }
    }

    fn activeWindow(h: *Host) ?*App {
        if (h.windows.items.len == 0) return null;
        for (h.windows.items) |w| if (w.focused) return w;
        return h.windows.items[0];
    }

    fn handleMsg(h: *Host, pipe: c.HANDLE, argv: []const []const u8) void {
        if (argv.len == 0) {
            win_server.sendMsgReply(pipe, false, "missing command");
            return;
        }
        const cmd = argv[0];
        if (std.mem.eql(u8, cmd, "ping")) {
            win_server.sendMsgReply(pipe, true, "pong");
            return;
        }
        if (std.mem.eql(u8, cmd, "quit") or std.mem.eql(u8, cmd, "shutdown")) {
            h.quit_requested = true;
            win_server.sendMsgReply(pipe, true, "ok");
            return;
        }
        if (std.mem.eql(u8, cmd, "ls")) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(h.gpa);
            for (h.windows.items, 0..) |w, wi| {
                const line = std.fmt.allocPrint(h.gpa, "win {d}\ttabs={d}\tpanes={d}\trenderer={s}\n", .{
                    wi,
                    w.workspace.tabs.items.len,
                    w.panes.items.len,
                    w.renderer.gpu.backendName(),
                }) catch continue;
                defer h.gpa.free(line);
                out.appendSlice(h.gpa, line) catch {};
            }
            win_server.sendMsgReply(pipe, true, out.items);
            return;
        }
        if (std.mem.eql(u8, cmd, "sessions") or std.mem.eql(u8, cmd, "ls-sessions")) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(h.gpa);
            for (h.detached.items) |ds| {
                const line = std.fmt.allocPrint(h.gpa, "{s}\tdetached\n", .{ds.name}) catch continue;
                defer h.gpa.free(line);
                out.appendSlice(h.gpa, line) catch {};
            }
            for (h.windows.items) |w| if (w.session_name) |sn| {
                const line = std.fmt.allocPrint(h.gpa, "{s}\tattached\n", .{sn}) catch continue;
                defer h.gpa.free(line);
                out.appendSlice(h.gpa, line) catch {};
            };
            win_server.sendMsgReply(pipe, true, out.items);
            return;
        }
        if (std.mem.eql(u8, cmd, "new-window")) {
            var prof: ?[]const u8 = null;
            var cwd: ?[]const u8 = null;
            var cmd_args: std.ArrayList([]const u8) = .empty;
            defer cmd_args.deinit(h.gpa);
            var j: usize = 1;
            while (j < argv.len) : (j += 1) {
                if (std.mem.startsWith(u8, argv[j], "--profile=")) {
                    prof = argv[j]["--profile=".len..];
                } else if (std.mem.startsWith(u8, argv[j], "--cwd=")) {
                    cwd = argv[j]["--cwd=".len..];
                } else if (std.mem.eql(u8, argv[j], "--")) {
                    j += 1;
                    while (j < argv.len) : (j += 1) cmd_args.append(h.gpa, argv[j]) catch {};
                    break;
                } else {
                    cmd_args.append(h.gpa, argv[j]) catch {};
                }
            }
            _ = h.createWindow(.{ .profile_name = prof, .cwd_override = cwd, .argv = cmd_args.items }) catch |err| {
                const msg = std.fmt.allocPrint(h.gpa, "new-window failed: {t}", .{err}) catch "new-window failed";
                defer h.gpa.free(msg);
                win_server.sendMsgReply(pipe, false, msg);
                return;
            };
            win_server.sendMsgReply(pipe, true, "ok");
            return;
        }
        if (std.mem.eql(u8, cmd, "detach")) {
            const w = h.activeWindow() orelse {
                win_server.sendMsgReply(pipe, false, "no active window");
                return;
            };
            const name = if (argv.len >= 2) argv[1] else (w.session_name orelse "default");
            if (!win_server.isValidSessionName(name)) {
                win_server.sendMsgReply(pipe, false, "invalid session name");
                return;
            }
            h.detachWindow(w, name) catch |err| {
                const msg = std.fmt.allocPrint(h.gpa, "detach failed: {t}", .{err}) catch "detach failed";
                defer h.gpa.free(msg);
                win_server.sendMsgReply(pipe, false, msg);
                return;
            };
            win_server.sendMsgReply(pipe, true, "ok");
            return;
        }
        if (std.mem.eql(u8, cmd, "attach")) {
            if (argv.len < 2 or !win_server.isValidSessionName(argv[1])) {
                win_server.sendMsgReply(pipe, false, "invalid session name");
                return;
            }
            _ = h.attachOrCreate(argv[1], null, &.{}, &.{}, null) catch |err| {
                const msg = std.fmt.allocPrint(h.gpa, "attach failed: {t}", .{err}) catch "attach failed";
                defer h.gpa.free(msg);
                win_server.sendMsgReply(pipe, false, msg);
                return;
            };
            win_server.sendMsgReply(pipe, true, "ok");
            return;
        }
        if (std.mem.eql(u8, cmd, "kill-session")) {
            if (argv.len < 2) {
                win_server.sendMsgReply(pipe, false, "missing session name");
                return;
            }
            for (h.detached.items, 0..) |ds, i| {
                if (std.mem.eql(u8, ds.name, argv[1])) {
                    h.gpa.free(ds.name);
                    destroyWindowApp(ds.app, 0);
                    _ = h.detached.swapRemove(i);
                    win_server.sendMsgReply(pipe, true, "ok");
                    return;
                }
            }
            win_server.sendMsgReply(pipe, false, "session not found");
            return;
        }
        if (std.mem.eql(u8, cmd, "reload-config")) {
            for (h.windows.items) |w| w.checkConfig(true);
            win_server.sendMsgReply(pipe, true, "ok");
            return;
        }
        if (std.mem.eql(u8, cmd, "notify")) {
            const w = h.activeWindow() orelse {
                win_server.sendMsgReply(pipe, false, "no active window");
                return;
            };
            const title = if (argv.len >= 2) argv[1] else "zterm";
            const body = if (argv.len >= 3) argv[2] else "";
            w.notifier.notify(title, body, 1);
            win_server.sendMsgReply(pipe, true, "ok");
            return;
        }

        const w = h.activeWindow() orelse {
            win_server.sendMsgReply(pipe, false, "no active window");
            return;
        };
        if (std.mem.eql(u8, cmd, "tabs")) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(h.gpa);
            for (w.workspace.tabs.items, 0..) |tab, ti| {
                const line = std.fmt.allocPrint(h.gpa, "{d}\t{s}{s}\n", .{
                    ti,
                    if (ti == w.workspace.active_tab) "* " else "",
                    if (tab.title) |tt| (if (tt.len > 0) tt else "tab") else "tab",
                }) catch continue;
                defer h.gpa.free(line);
                out.appendSlice(h.gpa, line) catch {};
            }
            win_server.sendMsgReply(pipe, true, out.items);
        } else if (std.mem.eql(u8, cmd, "new-tab")) {
            w.newTab(if (argv.len > 1) argv[1..] else null);
            win_server.sendMsgReply(pipe, true, "ok");
        } else if (std.mem.eql(u8, cmd, "split")) {
            const dir: mux.SplitDir = if (argv.len >= 2 and (std.mem.eql(u8, argv[1], "vertical") or std.mem.eql(u8, argv[1], "v") or std.mem.eql(u8, argv[1], "down")))
                .vertical
            else
                .horizontal;
            w.splitPane(dir);
            win_server.sendMsgReply(pipe, true, "ok");
        } else if (std.mem.eql(u8, cmd, "close-pane")) {
            if (w.panes.items.len > 0) w.closePane(w.activePane(), true);
            win_server.sendMsgReply(pipe, true, "ok");
        } else if (std.mem.eql(u8, cmd, "rename-tab")) {
            if (argv.len >= 2) {
                w.workspace.renameTab(w.workspace.active_tab, argv[1]) catch {};
                w.redraw();
            }
            win_server.sendMsgReply(pipe, true, "ok");
        } else if (std.mem.eql(u8, cmd, "pin-tab")) {
            if (w.workspace.tabs.items.len > w.workspace.active_tab) {
                const tab = &w.workspace.tabs.items[w.workspace.active_tab];
                tab.pinned = !tab.pinned;
                w.redraw();
            }
            win_server.sendMsgReply(pipe, true, "ok");
        } else if (std.mem.eql(u8, cmd, "broadcast")) {
            const on = if (argv.len >= 2)
                if (std.mem.eql(u8, argv[1], "on")) true else if (std.mem.eql(u8, argv[1], "off")) false else !w.broadcast_input
            else
                !w.broadcast_input;
            w.setBroadcastInput(on);
            win_server.sendMsgReply(pipe, true, if (on) "on" else "off");
        } else if (std.mem.eql(u8, cmd, "send-text")) {
            if (argv.len >= 2 and w.panes.items.len > 0) {
                w.writeInput(w.activePane(), argv[1]);
            }
            win_server.sendMsgReply(pipe, true, "ok");
        } else if (std.mem.eql(u8, cmd, "set-font-size")) {
            if (argv.len >= 2) {
                const sz = std.fmt.parseFloat(f32, argv[1]) catch {
                    win_server.sendMsgReply(pipe, false, "invalid font size");
                    return;
                };
                w.setFontSize(std.math.clamp(sz, 4.0, 96.0));
                win_server.sendMsgReply(pipe, true, "ok");
            } else {
                win_server.sendMsgReply(pipe, false, "missing size");
            }
        } else if (std.mem.eql(u8, cmd, "set-opacity")) {
            if (argv.len >= 2) {
                const op = std.fmt.parseFloat(f32, argv[1]) catch {
                    win_server.sendMsgReply(pipe, false, "invalid opacity");
                    return;
                };
                w.cfg.opacity = std.math.clamp(op, 0.0, 1.0);
                w.cfg.modules.appearance.opacity = w.cfg.opacity;
                w.syncGpuAndFont();
                w.applyOpacity();
                w.redraw();
                win_server.sendMsgReply(pipe, true, "ok");
            } else {
                win_server.sendMsgReply(pipe, false, "missing opacity");
            }
        } else if (std.mem.eql(u8, cmd, "set-theme")) {
            if (argv.len >= 2) {
                if (std.mem.eql(u8, argv[1], "dark") or std.mem.eql(u8, argv[1], "light") or std.mem.eql(u8, argv[1], "auto")) {
                    const is_dark = if (std.mem.eql(u8, argv[1], "auto")) detectWindowsDarkTheme() else std.mem.eql(u8, argv[1], "dark");
                    w.cfg.theme = if (std.mem.eql(u8, argv[1], "auto")) .auto else if (is_dark) .dark else .light;
                    w.cfg.modules.theme.mode = w.cfg.theme;
                    applyDwmDarkMode(w.hwnd, is_dark);
                    for (w.panes.items) |p| {
                        var tfx: appmod.Effects = .{};
                        p.acquire();
                        p.state.setTheme(is_dark, &tfx);
                        p.unlock();
                        if (tfx.write_len > 0) p.pty.write(tfx.writeSlice());
                    }
                    w.redraw();
                    win_server.sendMsgReply(pipe, true, "ok");
                    return;
                }
                var arena = std.heap.ArenaAllocator.init(h.gpa);
                defer arena.deinit();
                if (config.themes.resolveTheme(arena.allocator(), h.sys, argv[1])) |entry| {
                    w.applyThemeEntry(entry, true);
                    w.cfg.theme = if (entry.is_dark) .dark else .light;
                    w.cfg.modules.theme.mode = w.cfg.theme;
                    applyDwmDarkMode(w.hwnd, entry.is_dark);
                    w.redraw();
                    win_server.sendMsgReply(pipe, true, "ok");
                    return;
                }
                win_server.sendMsgReply(pipe, false, "unknown theme");
                return;
            }
            win_server.sendMsgReply(pipe, false, "usage: set-theme <dark|light|auto|NAME>");
        } else if (std.mem.eql(u8, cmd, "themes")) {
            var arena = std.heap.ArenaAllocator.init(h.gpa);
            defer arena.deinit();
            const list = config.themes.listThemes(arena.allocator(), h.sys) catch {
                win_server.sendMsgReply(pipe, false, "failed to list themes");
                return;
            };
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(h.gpa);
            for (list) |t| {
                const line = std.fmt.allocPrint(h.gpa, "{s}\t{s}\n", .{ t.name, if (t.is_dark) "dark" else "light" }) catch continue;
                defer h.gpa.free(line);
                out.appendSlice(h.gpa, line) catch {};
            }
            win_server.sendMsgReply(pipe, true, out.items);
        } else if (std.mem.eql(u8, cmd, "profiles")) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(h.gpa);
            for (w.cfg.profiles) |pr| {
                const line = std.fmt.allocPrint(h.gpa, "{s}\n", .{pr.name}) catch continue;
                defer h.gpa.free(line);
                out.appendSlice(h.gpa, line) catch {};
            }
            win_server.sendMsgReply(pipe, true, out.items);
        } else if (std.mem.eql(u8, cmd, "save-session")) {
            w.saveSession(if (argv.len >= 2) argv[1] else null) catch {
                win_server.sendMsgReply(pipe, false, "save-session failed");
                return;
            };
            win_server.sendMsgReply(pipe, true, "ok");
        } else if (std.mem.eql(u8, cmd, "restore-session")) {
            w.restoreSession(if (argv.len >= 2) argv[1] else null) catch {
                win_server.sendMsgReply(pipe, false, "restore-session failed");
                return;
            };
            win_server.sendMsgReply(pipe, true, "ok");
        } else if (std.mem.eql(u8, cmd, "get-text")) {
            if (w.panes.items.len == 0) {
                win_server.sendMsgReply(pipe, true, "");
                return;
            }
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(h.gpa);
            const ap = w.activePane();
            ap.acquire();
            _ = ap.state.extractScrollback(h.gpa, &out) catch {};
            ap.unlock();
            win_server.sendMsgReply(pipe, true, out.items);
        } else if (std.mem.eql(u8, cmd, "config-editor")) {
            const sub = if (argv.len >= 2) argv[1] else "open";
            if (std.mem.eql(u8, sub, "open")) {
                w.openConfigEditor();
                win_server.sendMsgReply(pipe, true, "ok");
            } else if (std.mem.eql(u8, sub, "close") or std.mem.eql(u8, sub, "cancel")) {
                w.revertConfigEditor(true);
                win_server.sendMsgReply(pipe, true, "ok");
            } else if (std.mem.eql(u8, sub, "revert")) {
                w.revertConfigEditor(false);
                win_server.sendMsgReply(pipe, true, "ok");
            } else {
                win_server.sendMsgReply(pipe, false, "usage: config-editor [open|close|cancel|revert]");
            }
        } else if (std.mem.eql(u8, cmd, "modules")) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(h.gpa);
            w.cfg.modules.formatStatus(h.gpa, &out) catch {};
            win_server.sendMsgReply(pipe, true, out.items);
        } else if (std.mem.eql(u8, cmd, "module")) {
            if (argv.len < 3) {
                win_server.sendMsgReply(pipe, false, "usage: module <name> <on|off|toggle>");
                return;
            }
            const st: config.modules.ToggleState = if (std.mem.eql(u8, argv[2], "on"))
                .on
            else if (std.mem.eql(u8, argv[2], "off"))
                .off
            else if (std.mem.eql(u8, argv[2], "toggle"))
                .toggle
            else {
                win_server.sendMsgReply(pipe, false, "expected on|off|toggle");
                return;
            };
            if (!w.cfg.modules.setEnabled(argv[1], st)) {
                win_server.sendMsgReply(pipe, false, "unknown module");
                return;
            }
            w.workspace.show_single_tab_bar = (w.cfg.modules.mux.show_tab_bar == .always) or w.broadcast_input;
            for (w.panes.items) |pane| {
                pane.acquire();
                pane.state.cfg.modules = w.cfg.modules;
                pane.state.syncModules();
                pane.unlock();
            }
            w.syncGpuAndFont();
            w.applyOpacity();
            if (!w.cfg.modules.ime.enabled) {
                w.ime_preedit.clearRetainingCapacity();
            }
            if (std.mem.eql(u8, argv[1], "ligatures") or std.mem.eql(u8, argv[1], "color_emoji")) {
                w.reloadFont();
            }
            w.relayout();
            win_server.sendMsgReply(pipe, true, "ok");
        } else {
            const msg = std.fmt.allocPrint(h.gpa, "unknown command: {s}", .{cmd}) catch "unknown command";
            defer h.gpa.free(msg);
            win_server.sendMsgReply(pipe, false, msg);
        }
    }

    fn run(h: *Host) void {
        while (!h.quit_requested) {
            // Drain IPC requests before handling window events.
            if (h.pipe_server) |ps| {
                while (ps.popPending()) |pr| h.handlePending(pr);
            }
            if (h.quit_requested) break;

            var msg: c.MSG = undefined;
            while (c.PeekMessageW(&msg, null, 0, 0, c.PM_REMOVE) != 0) {
                if (msg.message == c.WM_QUIT) {
                    h.quit_requested = true;
                    break;
                }
                const is_key = msg.message == c.WM_KEYDOWN or msg.message == c.WM_SYSKEYDOWN;
                if (is_key) {
                    const ptr = c.GetWindowLongPtrW(msg.hwnd, GWLP_USERDATA_IDX);
                    if (ptr != 0) {
                        const a: *App = @ptrFromInt(@as(usize, @bitCast(ptr)));
                        const kind: input.KeyEventKind = if ((@as(usize, @bitCast(msg.lParam)) & (1 << 30)) != 0) .repeat else .press;
                        if (a.key(@intCast(msg.wParam), kind)) continue;
                    }
                } else if (msg.message == c.WM_KEYUP or msg.message == c.WM_SYSKEYUP) {
                    const ptr = c.GetWindowLongPtrW(msg.hwnd, GWLP_USERDATA_IDX);
                    if (ptr != 0) {
                        const a: *App = @ptrFromInt(@as(usize, @bitCast(ptr)));
                        _ = a.key(@intCast(msg.wParam), .release);
                    }
                }
                _ = c.TranslateMessage(&msg);
                _ = c.DispatchMessageW(&msg);
            }
            if (h.quit_requested) break;

            // Reap closed windows cleanly.
            var wi: usize = 0;
            while (wi < h.windows.items.len) {
                const a = h.windows.items[wi];
                if (a.should_quit or a.reapClosedPanes()) {
                    _ = h.windows.swapRemove(wi);
                    destroyWindowApp(a, 0);
                    continue;
                }
                wi += 1;
            }
            if (!h.server_mode and h.windows.items.len == 0 and h.detached.items.len == 0) return;

            var rendered = false;
            for (h.windows.items) |a| {
                if (a.dirty.load(.acquire) and c.IsIconic(a.hwnd) == 0) {
                    a.render();
                    rendered = true;
                }
            }
            if (rendered) continue;

            var handles: [63]c.HANDLE = undefined;
            var count: u32 = 0;
            handles[count] = h.wake;
            count += 1;
            var truncated = false;
            outer: for (h.windows.items) |a| {
                for (a.panes.items) |p| {
                    if (p.pty.process != null) {
                        if (count < handles.len) {
                            handles[count] = p.pty.process;
                            count += 1;
                        } else {
                            truncated = true;
                            break :outer;
                        }
                    }
                }
            }
            const timeout: c.DWORD = if (truncated) 100 else c.INFINITE;
            _ = c.MsgWaitForMultipleObjectsEx(count, &handles, timeout, c.QS_ALLINPUT, c.MWMO_INPUTAVAILABLE);
        }
    }
};

fn fontPixels(points: f32, dpi: u32) f32 {
    return points * @as(f32, @floatFromInt(dpi)) / 72;
}

fn wndProc(hwnd: c.HWND, msg: c.UINT, wp: c.WPARAM, lp: c.LPARAM) callconv(.c) c.LRESULT {
    const ptr = c.GetWindowLongPtrW(hwnd, GWLP_USERDATA_IDX);
    if (ptr != 0) {
        const a: *App = @ptrFromInt(@as(usize, @bitCast(ptr)));
        if (a.message(msg, wp, lp)) |r| return r;
    }
    return c.DefWindowProcW(hwnd, msg, wp, lp);
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    const sys: config.System = .{ .io = init.io, .env = init.environ_map };
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var cfg_override: ?[]const u8 = null;
    var check_config_mode = false;
    var check_config_target: ?[]const u8 = null;
    var init_config_mode = false;
    var init_config_target: ?[]const u8 = null;
    var force_flag = false;
    var list_profiles_mode = false;
    var open_editor = false;
    var server_mode = false;
    var client_mode = false;
    var pipe_override: ?[]const u8 = null;
    var attach_name: ?[]const u8 = null;
    var profile_name: ?[]const u8 = null;
    var shell_override: ?[]const u8 = null;
    var wd_override: ?[]const u8 = null;
    var cols_override: ?usize = null;
    var lines_override: ?usize = null;
    var history_override: ?usize = null;
    var restore_session = false;
    var session_override: ?[]const u8 = null;
    var theme_override: ?config.Theme = null;
    var renderer_override: ?config.RendererMode = null;
    var opacity_override: ?f32 = null;
    var opacity_cells_override = false;
    var blur_override = false;
    var log_latency = if (init.environ_map.get("ZTERM_LATENCY_LOG")) |v| std.mem.eql(u8, v, "1") else false;
    var cmd: std.ArrayList([]const u8) = .empty;

    if (args.len >= 2 and std.mem.eql(u8, args[1], "msg")) {
        var sock: ?[]const u8 = null;
        var rest: std.ArrayList([]const u8) = .empty;
        var j: usize = 2;
        while (j < args.len) : (j += 1) {
            const a = args[j];
            if (std.mem.startsWith(u8, a, "--socket=")) {
                sock = a["--socket=".len..];
            } else if ((std.mem.eql(u8, a, "--socket") or std.mem.eql(u8, a, "-s")) and j + 1 < args.len) {
                j += 1;
                sock = args[j];
            } else if (std.mem.startsWith(u8, a, "--server-socket=")) {
                sock = a["--server-socket=".len..];
            } else {
                try rest.append(arena.allocator(), a);
            }
        }
        const env_sock = init.environ_map.get("ZTERM_LISTEN_SOCKET");
        const sp = sock orelse env_sock orelse try win_server.defaultPipeName(gpa, init.environ_map);
        defer if (sock == null and env_sock == null) gpa.free(sp);
        const rep = win_server.runMsg(gpa, sp, rest.items) catch |err| {
            const msg = std.fmt.allocPrint(gpa, "zterm msg: failed ({t}): {s}\n", .{ err, sp }) catch "zterm msg: failed\n";
            defer gpa.free(msg);
            writeConsole(true, msg);
            c.ExitProcess(1);
        };
        defer gpa.free(rep.body);
        if (rep.body.len > 0) {
            writeConsole(!rep.ok, rep.body);
            if (rep.body[rep.body.len - 1] != '\n') writeConsole(!rep.ok, "\n");
        }
        c.ExitProcess(if (rep.ok) 0 else 1);
    }

    if (args.len >= 2 and std.mem.eql(u8, args[1], "init-config")) {
        var target: ?[]const u8 = null;
        var force = false;
        var j: usize = 2;
        while (j < args.len) : (j += 1) {
            const a = args[j];
            if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
                writeConsole(false, usage_text);
                c.ExitProcess(0);
            } else if (std.mem.eql(u8, a, "--force") or std.mem.eql(u8, a, "-f")) {
                force = true;
            } else if (std.mem.startsWith(u8, a, "--config=")) {
                target = a["--config=".len..];
            } else if (std.mem.eql(u8, a, "--config") and j + 1 < args.len) {
                j += 1;
                target = args[j];
            } else {
                const msg = std.fmt.allocPrint(gpa, "zterm init-config: unknown option: {s}\n", .{a}) catch "zterm init-config: unknown option\n";
                writeConsole(true, msg);
                c.ExitProcess(1);
            }
        }
        printInitConfig(gpa, arena.allocator(), sys, target, force);
    }

    if (args.len >= 2 and std.mem.eql(u8, args[1], "theme")) {
        const sub = if (args.len >= 3) args[2] else "list";
        if (std.mem.eql(u8, sub, "list")) {
            const list = try config.themes.listThemes(arena.allocator(), sys);
            for (list) |t| {
                const line = std.fmt.allocPrint(gpa, "{s}\t{s}\t{s}\n", .{
                    t.name,
                    if (t.is_dark) "dark" else "light",
                    if (t.builtin) "builtin" else "user",
                }) catch continue;
                defer gpa.free(line);
                writeConsole(false, line);
            }
            c.ExitProcess(0);
        } else if (std.mem.eql(u8, sub, "install")) {
            if (args.len < 4) {
                writeConsole(true, "zterm theme install: missing file path\n");
                c.ExitProcess(1);
            }
            const src_path = args[3];
            var name_ov: ?[]const u8 = null;
            var j: usize = 4;
            while (j < args.len) : (j += 1) {
                if (std.mem.startsWith(u8, args[j], "--name=")) {
                    name_ov = args[j]["--name=".len..];
                } else if (std.mem.eql(u8, args[j], "--name") and j + 1 < args.len) {
                    j += 1;
                    name_ov = args[j];
                } else {
                    const msg = std.fmt.allocPrint(gpa, "zterm theme install: unknown option: {s}\n", .{args[j]}) catch "zterm theme install: unknown option\n";
                    writeConsole(true, msg);
                    c.ExitProcess(1);
                }
            }
            var rep: config.validate.Report = .{};
            defer rep.deinit(gpa);
            const dst = config.themes.installTheme(gpa, arena.allocator(), sys, src_path, name_ov, &rep) catch |err| {
                if (!rep.ok()) {
                    const body = try rep.formatAlloc(gpa);
                    defer gpa.free(body);
                    writeConsole(true, body);
                } else {
                    const msg = std.fmt.allocPrint(gpa, "zterm theme install: {t}\n", .{err}) catch "zterm theme install failed\n";
                    writeConsole(true, msg);
                }
                c.ExitProcess(1);
            };
            const msg = std.fmt.allocPrint(gpa, "Installed theme: {s}\n", .{dst}) catch "Installed theme\n";
            writeConsole(false, msg);
            c.ExitProcess(0);
        } else if (std.mem.eql(u8, sub, "remove")) {
            if (args.len < 4) {
                writeConsole(true, "zterm theme remove: missing theme name\n");
                c.ExitProcess(1);
            }
            const dst = config.themes.removeTheme(arena.allocator(), sys, args[3]) catch |err| {
                const msg = std.fmt.allocPrint(gpa, "zterm theme remove: {t}\n", .{err}) catch "zterm theme remove failed\n";
                writeConsole(true, msg);
                c.ExitProcess(1);
            };
            const msg = std.fmt.allocPrint(gpa, "Removed theme: {s}\n", .{dst}) catch "Removed theme\n";
            writeConsole(false, msg);
            c.ExitProcess(0);
        } else {
            const msg = std.fmt.allocPrint(gpa, "zterm theme: unknown subcommand: {s}\n", .{sub}) catch "zterm theme: unknown subcommand\n";
            writeConsole(true, msg);
            c.ExitProcess(1);
        }
    }

    var arg_start: usize = 1;
    if (args.len >= 2 and std.mem.eql(u8, args[1], "settings")) {
        open_editor = true;
        arg_start = 2;
    }

    var i: usize = arg_start;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--") or std.mem.eql(u8, a, "-e")) {
            i += 1;
            while (i < args.len) : (i += 1) try cmd.append(init.arena.allocator(), args[i]);
            break;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            writeConsole(false, usage_text);
            c.ExitProcess(0);
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            writeConsole(false, "zterm " ++ core.terminal.version ++ "\n");
            c.ExitProcess(0);
        } else if (std.mem.eql(u8, a, "--config-editor")) {
            open_editor = true;
        } else if (std.mem.eql(u8, a, "--check-config")) {
            check_config_mode = true;
        } else if (std.mem.startsWith(u8, a, "--check-config=")) {
            check_config_mode = true;
            check_config_target = a["--check-config=".len..];
        } else if (std.mem.eql(u8, a, "--init-config")) {
            init_config_mode = true;
        } else if (std.mem.startsWith(u8, a, "--init-config=")) {
            init_config_mode = true;
            init_config_target = a["--init-config=".len..];
        } else if (std.mem.eql(u8, a, "--force") or std.mem.eql(u8, a, "-f")) {
            force_flag = true;
        } else if (std.mem.eql(u8, a, "--list-profiles")) {
            list_profiles_mode = true;
        } else if (std.mem.startsWith(u8, a, "--shell=")) {
            shell_override = a["--shell=".len..];
        } else if (std.mem.eql(u8, a, "--shell") and i + 1 < args.len) {
            i += 1;
            shell_override = args[i];
        } else if (std.mem.startsWith(u8, a, "--config=")) {
            cfg_override = a["--config=".len..];
        } else if (std.mem.eql(u8, a, "--config") and i + 1 < args.len) {
            i += 1;
            cfg_override = args[i];
        } else if (std.mem.startsWith(u8, a, "--profile=")) {
            profile_name = a["--profile=".len..];
        } else if (std.mem.eql(u8, a, "--profile") and i + 1 < args.len) {
            i += 1;
            profile_name = args[i];
        } else if (std.mem.startsWith(u8, a, "--working-directory=")) {
            wd_override = a["--working-directory=".len..];
        } else if ((std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "--working-directory")) and i + 1 < args.len) {
            i += 1;
            wd_override = args[i];
        } else if (std.mem.startsWith(u8, a, "--window-size-chars=")) {
            if (parseSize(a["--window-size-chars=".len..])) |sz| {
                cols_override = sz[0];
                lines_override = sz[1];
            }
        } else if ((std.mem.eql(u8, a, "-W") or std.mem.eql(u8, a, "--window-size-chars")) and i + 1 < args.len) {
            i += 1;
            if (parseSize(args[i])) |sz| {
                cols_override = sz[0];
                lines_override = sz[1];
            }
        } else if (std.mem.startsWith(u8, a, "--history=")) {
            history_override = std.fmt.parseInt(usize, a["--history=".len..], 10) catch null;
        } else if (std.mem.eql(u8, a, "--latency-log")) {
            log_latency = true;
        } else if (std.mem.eql(u8, a, "--restore-session")) {
            restore_session = true;
        } else if (std.mem.startsWith(u8, a, "--restore-session=")) {
            restore_session = true;
            session_override = a["--restore-session=".len..];
        } else if (std.mem.startsWith(u8, a, "--session=")) {
            session_override = a["--session=".len..];
        } else if (std.mem.startsWith(u8, a, "--theme=")) {
            const th = a["--theme=".len..];
            if (std.mem.eql(u8, th, "dark")) theme_override = .dark else if (std.mem.eql(u8, th, "light")) theme_override = .light else if (std.mem.eql(u8, th, "auto")) theme_override = .auto;
        } else if (std.mem.startsWith(u8, a, "--renderer=")) {
            renderer_override = std.meta.stringToEnum(config.RendererMode, a["--renderer=".len..]);
        } else if (std.mem.eql(u8, a, "--renderer") and i + 1 < args.len) {
            i += 1;
            renderer_override = std.meta.stringToEnum(config.RendererMode, args[i]);
        } else if (std.mem.startsWith(u8, a, "--opacity=")) {
            if (std.fmt.parseFloat(f32, a["--opacity=".len..]) catch null) |f| opacity_override = std.math.clamp(f, 0.0, 1.0);
        } else if (std.mem.eql(u8, a, "--opacity-cells")) {
            opacity_cells_override = true;
        } else if (std.mem.eql(u8, a, "--blur")) {
            blur_override = true;
        } else if (std.mem.eql(u8, a, "--server")) {
            server_mode = true;
        } else if (std.mem.startsWith(u8, a, "--server=")) {
            server_mode = true;
            pipe_override = a["--server=".len..];
        } else if (std.mem.eql(u8, a, "--client")) {
            client_mode = true;
        } else if (std.mem.startsWith(u8, a, "--client=")) {
            client_mode = true;
            pipe_override = a["--client=".len..];
        } else if (std.mem.startsWith(u8, a, "--socket=")) {
            pipe_override = a["--socket=".len..];
        } else if (std.mem.startsWith(u8, a, "--server-socket=")) {
            pipe_override = a["--server-socket=".len..];
        } else if (std.mem.startsWith(u8, a, "--attach=")) {
            attach_name = a["--attach=".len..];
        } else if (std.mem.eql(u8, a, "--attach") and i + 1 < args.len) {
            i += 1;
            attach_name = args[i];
        } else if (std.mem.startsWith(u8, a, "--session-name=")) {
            attach_name = a["--session-name=".len..];
        } else if (std.mem.eql(u8, a, "--session-name") and i + 1 < args.len) {
            i += 1;
            attach_name = args[i];
        } else if (a.len > 1 and a[0] == '-') {
            const msg = std.fmt.allocPrint(gpa, "zterm: unknown option: {s}\n", .{a}) catch "zterm: unknown option\n";
            writeConsole(true, msg);
            c.ExitProcess(1);
        } else {
            try cmd.append(init.arena.allocator(), a);
            while (i + 1 < args.len) {
                i += 1;
                try cmd.append(init.arena.allocator(), args[i]);
            }
            break;
        }
    }

    const path = cfg_override orelse if (check_config_mode or init_config_mode or list_profiles_mode)
        try config.defaultPath(gpa, sys)
    else
        try config.ensureDefaultPath(gpa, sys);
    if (check_config_mode) {
        const target = check_config_target orelse path;
        var rep = try config.checkConfig(gpa, sys, target);
        defer rep.deinit(gpa);
        if (rep.ok()) {
            const msg = std.fmt.allocPrint(gpa, "Config OK: {s}\n", .{target}) catch "Config OK\n";
            writeConsole(false, msg);
            c.ExitProcess(0);
        }
        const body = try rep.formatAlloc(gpa);
        defer gpa.free(body);
        writeConsole(true, body);
        c.ExitProcess(1);
    }

    if (init_config_mode) {
        printInitConfig(gpa, arena.allocator(), sys, init_config_target orelse cfg_override, force_flag);
    }

    if (list_profiles_mode) {
        const loaded = config.loadOrDefault(arena.allocator(), sys, path);
        for (loaded.profiles) |pr| {
            const line = std.fmt.allocPrint(gpa, "{s}\t{s}\t{s}\n", .{
                pr.name,
                pr.title orelse "",
                pr.cwd orelse "",
            }) catch continue;
            defer gpa.free(line);
            writeConsole(false, line);
        }
        c.ExitProcess(0);
    }

    if (client_mode or (attach_name != null and !server_mode)) {
        const sp = pipe_override orelse try win_server.defaultPipeName(gpa, init.environ_map);
        defer if (pipe_override == null) gpa.free(sp);
        if (attach_name) |sname| {
            if (!win_server.isValidSessionName(sname)) {
                writeConsole(true, "zterm: invalid session name\n");
                c.ExitProcess(1);
            }
            const code = win_server.runAttachClientWithCwd(gpa, sp, sname, wd_override, cmd.items, init.environ_map) catch |err| {
                const msg = std.fmt.allocPrint(gpa, "zterm: attach failed ({t}): {s}\n", .{ err, sp }) catch "zterm: attach failed\n";
                defer gpa.free(msg);
                writeConsole(true, msg);
                c.ExitProcess(1);
            };
            c.ExitProcess(code);
        }
        const code = win_server.runClientWithOptions(gpa, sp, profile_name, wd_override, cmd.items, init.environ_map) catch |err| {
            const msg = std.fmt.allocPrint(gpa, "zterm: connect failed ({t}): {s}\n", .{ err, sp }) catch "zterm: connect failed\n";
            defer gpa.free(msg);
            writeConsole(true, msg);
            c.ExitProcess(1);
        };
        c.ExitProcess(code);
    }

    const base_cfg = config.loadOrDefault(arena.allocator(), sys, path);
    arena.deinit();

    _ = c.SetProcessDpiAwarenessContext(@ptrFromInt(@as(usize, @bitCast(@as(isize, -4)))));
    const instance = c.GetModuleHandleW(null);
    const icon_lg = LoadImageW(instance, 1, IMAGE_ICON, 0, 0, LR_DEFAULTSIZE | LR_DEFAULTCOLOR);
    const icon_sm = LoadImageW(instance, 1, IMAGE_ICON, c.GetSystemMetrics(c.SM_CXSMICON), c.GetSystemMetrics(c.SM_CYSMICON), LR_DEFAULTCOLOR);

    var wc = std.mem.zeroes(c.WNDCLASSEXW);
    wc.cbSize = @sizeOf(c.WNDCLASSEXW);
    wc.style = c.CS_OWNDC;
    wc.lpfnWndProc = wndProc;
    wc.hInstance = instance;
    wc.hIcon = icon_lg;
    wc.hIconSm = icon_sm;
    wc.hCursor = LoadCursorW(null, 32513);
    wc.lpszClassName = L("zterm");
    if (c.RegisterClassExW(&wc) == 0) return error.RegisterClass;

    var qpc_freq_li: c.LARGE_INTEGER = std.mem.zeroes(c.LARGE_INTEGER);
    _ = c.QueryPerformanceFrequency(&qpc_freq_li);

    var host: Host = .{
        .gpa = gpa,
        .env = init.environ_map,
        .sys = sys,
        .cfg_path = path,
        .instance = instance,
        .class_name = wc.lpszClassName,
        .icon_sm = icon_sm,
        .wake = c.CreateEventW(null, 0, 0, null),
        .qpc_freq = qpc_freq_li.QuadPart,
        .server_mode = server_mode,
        .log_latency = log_latency,
        .default_renderer = renderer_override,
        .default_theme = theme_override,
        .default_shell = shell_override,
        .default_opacity = opacity_override,
        .default_opacity_cells = opacity_cells_override,
        .default_blur = blur_override,
        .class_registered = true,
    };
    defer host.deinit();

    if (server_mode) {
        const pn = if (pipe_override) |p|
            try win_server.normalizePipeName(gpa, p)
        else
            try win_server.defaultPipeName(gpa, init.environ_map);
        host.pipe_name = pn;
        host.pipe_server = try win_server.PipeServer.start(gpa, pn, host.wake);
    } else if (base_cfg.modules.ipc.enabled and base_cfg.modules.ipc.standalone_socket) {
        const pn = try win_server.defaultPidPipeName(gpa);
        if (win_server.PipeServer.start(gpa, pn, host.wake)) |ps| {
            host.pipe_name = pn;
            host.pipe_server = ps;
        } else |_| {
            gpa.free(pn);
        }
    }

    if (!server_mode) {
        _ = try host.createWindow(.{
            .cfg_override = cfg_override,
            .profile_name = profile_name,
            .shell_override = shell_override,
            .cwd_override = wd_override,
            .cols_override = cols_override,
            .lines_override = lines_override,
            .history_override = history_override,
            .theme_override = theme_override,
            .renderer_override = renderer_override,
            .opacity_override = opacity_override,
            .opacity_cells_override = opacity_cells_override,
            .blur_override = blur_override,
            .restore_session = restore_session,
            .session_override = session_override,
            .open_editor = open_editor,
            .argv = cmd.items,
            .session_name = attach_name,
        });
    }

    host.run();
    host.deinit();
    c.ExitProcess(0);
}
