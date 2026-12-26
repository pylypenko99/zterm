//! Win32 front end: window, input and the frame loop. Shared logic lives in `app`.
const std = @import("std");
const c = @import("c");
const appmod = @import("app");
const core = @import("core");
const Pty = @import("win/pty.zig").Pty;
const Font = @import("win/font.zig").Font;
const Gpu = @import("win/gpu.zig").Gpu;
const Renderer = @import("render").RendererFor(Gpu, Font);
const commandLine = @import("win/pty.zig").commandLine;
const input = @import("input");
const config = @import("config");
const Config = config.Config;

const L = std.unicode.utf8ToUtf16LeStringLiteral;
extern "user32" fn LoadCursorW(?*anyopaque, usize) callconv(.winapi) c.HCURSOR;
extern "user32" fn SetLayeredWindowAttributes(c.HWND, c.COLORREF, c.BYTE, c.DWORD) callconv(.winapi) c.WINBOOL;

const App = struct {
    gpa: std.mem.Allocator,
    state: appmod.State,
    /// Owns everything state.cfg points to.
    cfg_arena: std.heap.ArenaAllocator,
    cfg_path: []const u8,
    cfg_time: ?i96,
    sys: config.System,
    hwnd: c.HWND = null,
    pty: Pty,
    font: Font,
    renderer: Renderer,
    /// Guards `state`.
    lock: c.SRWLOCK = std.mem.zeroes(c.SRWLOCK),
    /// Set while the UI waits for `lock`, so that the reader steps aside.
    ui_waiting: std.atomic.Value(bool) = .init(false),
    dirty: std.atomic.Value(bool) = .init(true),
    wake: c.HANDLE = null,
    dpi: u32 = 96,
    wheel: i32 = 0,
    high_surrogate: u16 = 0,
    restore: c.WINDOWPLACEMENT = std.mem.zeroes(c.WINDOWPLACEMENT),
    fullscreen: bool = false,

    fn acquire(a: *App) void {
        a.ui_waiting.store(true, .release);
        c.AcquireSRWLockExclusive(&a.lock);
        a.ui_waiting.store(false, .release);
    }
    fn unlock(a: *App) void {
        c.ReleaseSRWLockExclusive(&a.lock);
    }

    fn redraw(a: *App) void {
        a.dirty.store(true, .release);
    }

    fn reader(arg: ?*anyopaque) callconv(.c) c.DWORD {
        const a: *App = @ptrCast(@alignCast(arg.?));
        const buf = a.gpa.alloc(u8, 1 << 20) catch return 1;
        while (a.pty.read(buf)) |data| {
            var i: usize = 0;
            while (i < data.len) {
                while (a.ui_waiting.load(.acquire)) std.atomic.spinLoopHint();
                c.AcquireSRWLockExclusive(&a.lock);
                const end = @min(i + (64 << 10), data.len);
                a.state.feed(data[i..end]);
                a.pty.write(a.state.term.reply.items);
                a.state.term.reply.clearRetainingCapacity();
                c.ReleaseSRWLockExclusive(&a.lock);
                i = end;
            }
            if (!a.dirty.swap(true, .acq_rel)) _ = c.SetEvent(a.wake);
        }
        return 0;
    }

    fn render(a: *App) void {
        a.dirty.store(false, .release);
        a.acquire();
        if (a.state.syncWait(c.GetTickCount64())) {
            a.unlock();
            a.redraw();
            c.Sleep(1);
            return;
        }
        a.handleEvents();
        const bg = a.state.term.colors.bg;
        const o = a.origin();
        const built = a.renderer.build(&a.state.term, &a.font, a.state.frame(o.x, o.y));
        a.unlock();
        built catch return;
        if (a.renderer.atlas_full) {
            a.renderer.clearAtlas();
            a.redraw();
            return;
        }
        a.renderer.present(bg) catch |e| std.log.err("present: {t}", .{e});
    }

    fn scaled(a: *const App, px: i32) i32 {
        return @divTrunc(px * @as(i32, @intCast(a.dpi)), 96);
    }

    fn origin(a: *const App) c.POINT {
        const eff = appmod.contentPadding(
            @intCast(a.renderer.gpu.width),
            @intCast(a.renderer.gpu.height),
            a.state.term.main.cols,
            a.state.term.main.lines,
            a.font.cell_w,
            a.font.cell_h,
            a.scaled(a.state.cfg.pad_x),
            a.scaled(a.state.cfg.pad_y),
            a.state.cfg.dynamic_padding,
        );
        return .{ .x = eff[0], .y = eff[1] };
    }

    fn handleEvents(a: *App) void {
        const e = a.state.term.events;
        a.state.term.events = .{};
        if (e.title and a.state.cfg.dynamic_title) {
            const w = std.unicode.utf8ToUtf16LeAllocZ(a.gpa, a.state.term.title.items) catch return;
            defer a.gpa.free(w);
            _ = c.SetWindowTextW(a.hwnd, w.ptr);
        }
        if (e.clipboard_set) a.setClipboard(a.state.term.clipboard.items);
        if (e.notification and a.state.cfg.modules.notifications.enabled) {
            if (!a.state.cfg.modules.notifications.only_unfocused or !a.state.focused) {
                _ = c.MessageBeep(0);
            }
        }
    }

    fn setClipboard(a: *App, text: []const u8) void {
        const w = std.unicode.utf8ToUtf16LeAllocZ(a.gpa, text) catch return;
        defer a.gpa.free(w);
        const mem = c.GlobalAlloc(c.GMEM_MOVEABLE, (w.len + 1) * 2) orelse return;
        const dst: [*]u16 = @ptrCast(@alignCast(c.GlobalLock(mem) orelse return));
        @memcpy(dst[0 .. w.len + 1], w[0 .. w.len + 1]);
        _ = c.GlobalUnlock(mem);
        if (c.OpenClipboard(a.hwnd) == 0) return;
        defer _ = c.CloseClipboard();
        _ = c.EmptyClipboard();
        _ = c.SetClipboardData(c.CF_UNICODETEXT, mem);
    }

    fn paste(a: *App) void {
        if (c.OpenClipboard(a.hwnd) == 0) return;
        defer _ = c.CloseClipboard();
        const h = c.GetClipboardData(c.CF_UNICODETEXT) orelse return;
        const src: [*:0]const u16 = @ptrCast(@alignCast(c.GlobalLock(h) orelse return));
        defer _ = c.GlobalUnlock(h);
        const text = std.unicode.utf16LeToUtf8Alloc(a.gpa, std.mem.span(src)) catch return;
        defer a.gpa.free(text);
        a.acquire();
        const safe = a.state.submitPaste(text);
        const bracketed = a.state.term.modes.bracketed_paste;
        if (safe) a.state.resetToBottom();
        a.unlock();
        if (!safe) {
            a.redraw();
            return;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a.gpa);
        appmod.State.formatPaste(a.gpa, text, bracketed, &out) catch return;
        a.pty.write(out.items);
        a.redraw();
    }

    fn copy(a: *App) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a.gpa);
        a.acquire();
        const ok = a.state.copySelection(a.gpa, true, &out) catch false;
        a.unlock();
        if (ok) a.setClipboard(out.items);
    }

    fn applyOpacity(a: *App) void {
        const eff_op = if (a.state.cfg.modules.appearance.enabled) a.state.cfg.opacity else 1.0;
        a.renderer.gpu.opacity = eff_op;
        if (!a.state.cfg.blur) {
            const ex = c.GetWindowLongPtrW(a.hwnd, c.GWL_EXSTYLE);
            if (eff_op < 0.999) {
                _ = c.SetWindowLongPtrW(a.hwnd, c.GWL_EXSTYLE, ex | c.WS_EX_LAYERED);
                _ = SetLayeredWindowAttributes(a.hwnd, 0, @intFromFloat(@round(eff_op * 255.0)), 2);
            } else if ((ex & c.WS_EX_LAYERED) != 0) {
                _ = c.SetWindowLongPtrW(a.hwnd, c.GWL_EXSTYLE, ex & ~@as(c.LONG_PTR, c.WS_EX_LAYERED));
            }
        }
    }

    fn applyEffects(a: *App, fx: *appmod.Effects) void {
        if (fx.write_len > 0) a.pty.write(fx.writeSlice());
        if (fx.copy) a.copy();
        if (fx.copyText()) |txt| a.setClipboard(txt);
        if (fx.copy_last_output) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a.gpa);
            a.acquire();
            const ok = a.state.extractLastOutput(a.gpa, &out) catch false;
            a.unlock();
            if (ok) a.setClipboard(out.items);
        }
        if (fx.confirm_paste_raw or fx.confirm_paste_flat) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a.gpa);
            a.acquire();
            const ok = if (a.state.takePendingPaste(a.gpa, fx.confirm_paste_flat, &out)) true else |_| false;
            a.state.resetToBottom();
            a.unlock();
            if (ok) a.pty.write(out.items);
            a.redraw();
        }
        if (fx.toggle_theme) {
            var tfx: appmod.Effects = .{};
            a.acquire();
            a.state.toggleTheme(&tfx);
            a.unlock();
            if (tfx.write_len > 0) a.pty.write(tfx.writeSlice());
            a.redraw();
        }
        if (fx.reload_config) a.checkConfig(true);
        if (fx.opacity_delta != 0) {
            a.state.cfg.opacity = std.math.clamp(a.state.cfg.opacity + fx.opacity_delta, 0.10, 1.0);
            a.applyOpacity();
            a.redraw();
        }
        if (fx.opacity_reset) {
            a.state.cfg.opacity = a.state.cfg.modules.appearance.opacity;
            a.applyOpacity();
            a.redraw();
        }
        if (fx.paste) a.paste();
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
        if (fx.quit) _ = c.DestroyWindow(a.hwnd);
        if (fx.openUrl()) |uri| a.openLink(uri);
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
        for ([_][]const u8{ "https://", "http://", "mailto:" }) |scheme| {
            if (!std.ascii.startsWithIgnoreCase(uri, scheme)) continue;
            const w = std.unicode.utf8ToUtf16LeAllocZ(a.gpa, uri) catch return;
            defer a.gpa.free(w);
            _ = c.ShellExecuteW(a.hwnd, L("open"), w.ptr, null, null, c.SW_SHOWNORMAL);
            return;
        }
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

    fn key(a: *App, vk: u32) bool {
        const k = keyFromVk(vk) orelse return false;
        const mods = heldMods();
        if (mods.alt and vk == c.VK_F4) return false;
        var fx: appmod.Effects = .{};
        a.acquire();
        const search_active = a.state.search.active;
        a.state.keyEvent(k, null, mods, .press, &fx);
        a.unlock();
        if (search_active and fx.unhandled) return false;
        if (fx.unhandled) return false;
        a.applyEffects(&fx);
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
        var fx: appmod.Effects = .{};
        a.acquire();
        if (a.state.search.active or a.state.vi_mode) {
            a.state.keyEvent(.char(cp), cp, heldMods(), .press, &fx);
            a.unlock();
            a.applyEffects(&fx);
            return;
        }
        a.state.resetToBottom();
        a.unlock();
        var buf: [5]u8 = undefined;
        buf[0] = 0x1b;
        const n = std.unicode.utf8Encode(cp, buf[1..]) catch return;
        a.pty.write(if (alt) buf[0 .. n + 1] else buf[1 .. n + 1]);
        a.redraw();
    }

    fn cellAt(a: *const App, x: i32, y: i32) [2]usize {
        const o = a.origin();
        const col = @divFloor(x - o.x, @as(i32, @intCast(a.font.cell_w)));
        const line = @divFloor(y - o.y, @as(i32, @intCast(a.font.cell_h)));
        return .{
            @intCast(std.math.clamp(col, 0, @as(i32, @intCast(a.state.term.main.cols - 1)))),
            @intCast(std.math.clamp(line, 0, @as(i32, @intCast(a.state.term.main.lines - 1)))),
        };
    }

    fn mouse(a: *App, msg: c.UINT, lp: c.LPARAM) void {
        const v: u32 = @truncate(@as(usize, @bitCast(lp)));
        const x: i32 = @as(i16, @bitCast(@as(u16, @truncate(v))));
        const y: i32 = @as(i16, @bitCast(@as(u16, @truncate(v >> 16))));
        const at = a.cellAt(x, y);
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
        a.acquire();
        a.state.mouseEvent(kind, button, at[0], at[1], x, y, @intCast(a.renderer.gpu.height), @intCast(@as(u32, @bitCast(c.GetMessageTime()))), @intCast(c.GetDoubleClickTime()), heldMods(), &fx);
        a.unlock();
        a.applyEffects(&fx);
    }

    fn wheelMoved(a: *App, delta: i32, lp: c.LPARAM) void {
        const shift = down(c.VK_SHIFT);
        a.acquire();
        const tracked = a.state.term.modes.mouse != .off and !shift;
        a.wheel += delta * if (tracked) 1 else a.state.cfg.scroll_multiplier;
        const n = @divTrunc(a.wheel, c.WHEEL_DELTA);
        a.wheel -= n * c.WHEEL_DELTA;
        if (n == 0) {
            a.unlock();
            return;
        }
        const v: u32 = @truncate(@as(usize, @bitCast(lp)));
        var p: c.POINT = .{ .x = @as(i16, @bitCast(@as(u16, @truncate(v)))), .y = @as(i16, @bitCast(@as(u16, @truncate(v >> 16)))) };
        _ = c.ScreenToClient(a.hwnd, &p);
        const at = a.cellAt(p.x, p.y);
        var fx: appmod.Effects = .{};
        a.state.wheelEvent(n, at[0], at[1], heldMods(), &fx);
        a.unlock();
        a.applyEffects(&fx);
    }

    fn setFontSize(a: *App, size: f32) void {
        a.state.font_size = std.math.clamp(size, 4, 200);
        a.reloadFont();
        a.resized(a.renderer.gpu.width, a.renderer.gpu.height);
    }

    fn checkConfig(a: *App, force: bool) void {
        if (!force and !a.state.cfg.live_reload) return;
        const time = config.modified(a.sys, a.cfg_path);
        if (!force and (time == null or time == a.cfg_time)) return;
        var arena = std.heap.ArenaAllocator.init(a.gpa);
        const cfg = config.load(arena.allocator(), a.sys, a.cfg_path) catch {
            arena.deinit();
            return;
        };
        a.cfg_time = time;
        const old = a.cfg_arena;
        const old_theme_mode = a.state.cfg.modules.theme.mode;
        const size_changed = cfg.font_size != a.state.cfg.font_size;
        var tfx: appmod.Effects = .{};
        a.acquire();
        a.state.cfg = cfg;
        a.cfg_arena = arena;
        if (size_changed) a.state.font_size = cfg.font_size;
        a.state.dark_palette = cfg.colors;
        a.state.light_palette = cfg.colors_light orelse core.palette.lightDefault();
        a.state.syncModules();
        const want_dark = if (cfg.modules.theme.mode != old_theme_mode)
            cfg.modules.theme.mode == .dark
        else
            a.state.term.is_dark;
        a.state.setTheme(want_dark, &tfx);
        if (!cfg.cursor.blink) a.state.cursor_on = true;
        a.unlock();
        if (tfx.write_len > 0) a.pty.write(tfx.writeSlice());
        a.applyOpacity();
        a.reloadFont();
        old.deinit();
        _ = c.SetTimer(a.hwnd, 1, cfg.blink_interval, null);
        a.resized(a.renderer.gpu.width, a.renderer.gpu.height);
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
        const cols = @max(2, (w -| @as(u32, @intCast(a.scaled(a.state.cfg.pad_x) * 2))) / a.font.cell_w);
        const lines = @max(1, (h -| @as(u32, @intCast(a.scaled(a.state.cfg.pad_y) * 2))) / a.font.cell_h);
        a.acquire();
        const changed = a.state.resize(cols, lines) catch false;
        a.unlock();
        if (changed) a.pty.resize(cols, lines);
        a.render();
    }

    fn reloadFont(a: *App) void {
        const cfg = a.state.cfg;
        const f = Font.initEx(a.gpa, cfg.font_family, cfg.font_bold, cfg.font_italic, cfg.font_bold_italic, fontPixels(a.state.font_size, a.dpi), cfg.font_offset_x, cfg.font_offset_y) catch return;
        a.font.deinit();
        a.font = f;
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
                a.acquire();
                const over_url = a.state.hovered_url != null;
                a.unlock();
                _ = c.SetCursor(LoadCursorW(null, if (over_url) 32649 else 32513));
                return 1;
            } else return null,
            c.WM_CHAR => a.char(@truncate(wp), false),
            c.WM_SYSCHAR => if (wp == ' ') return null else a.char(@truncate(wp), true),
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
                a.acquire();
                a.state.focused = msg == c.WM_SETFOCUS;
                const wanted = a.state.term.modes.focus;
                const focused = a.state.focused;
                a.unlock();
                if (wanted) a.pty.write(if (focused) "\x1b[I" else "\x1b[O");
                a.redraw();
            },
            c.WM_TIMER => {
                a.checkConfig(false);
                a.acquire();
                a.state.cursor_on = !a.state.cursor_on;
                a.unlock();
                a.redraw();
            },
            c.WM_DPICHANGED => {
                a.dpi = @intCast(wp & 0xffff);
                a.reloadFont();
                const r: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                _ = c.SetWindowPos(a.hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, c.SWP_NOZORDER | c.SWP_NOACTIVATE);
            },
            c.WM_DESTROY => c.PostQuitMessage(0),
            else => return null,
        }
        return 0;
    }

    fn run(a: *App) void {
        const handles = [_]c.HANDLE{ a.wake, a.pty.process };
        while (true) {
            var msg: c.MSG = undefined;
            while (c.PeekMessageW(&msg, null, 0, 0, c.PM_REMOVE) != 0) {
                if (msg.message == c.WM_QUIT) return;
                const is_key = msg.message == c.WM_KEYDOWN or msg.message == c.WM_SYSKEYDOWN;
                if (is_key and a.key(@intCast(msg.wParam))) continue;
                _ = c.TranslateMessage(&msg);
                _ = c.DispatchMessageW(&msg);
            }
            if (a.dirty.load(.acquire) and c.IsIconic(a.hwnd) == 0) {
                _ = c.WaitForSingleObjectEx(a.renderer.gpu.waitable, 100, 0);
                a.render();
                continue;
            }
            const r = c.MsgWaitForMultipleObjectsEx(handles.len, &handles, c.INFINITE, c.QS_ALLINPUT, c.MWMO_INPUTAVAILABLE);
            if (r == c.WAIT_OBJECT_0 + 1) return;
        }
    }
};

var app: App = undefined;
var app_live = false;

fn fontPixels(points: f32, dpi: u32) f32 {
    return points * @as(f32, @floatFromInt(dpi)) / 72;
}

fn wndProc(hwnd: c.HWND, msg: c.UINT, wp: c.WPARAM, lp: c.LPARAM) callconv(.c) c.LRESULT {
    if (app_live) if (app.message(msg, wp, lp)) |r| return r;
    return c.DefWindowProcW(hwnd, msg, wp, lp);
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    const sys: config.System = .{ .io = init.io, .env = init.environ_map };
    const path = try config.defaultPath(gpa, sys);
    const cfg = config.loadOrDefault(arena.allocator(), sys, path);
    const title = try std.unicode.utf8ToUtf16LeAllocZ(gpa, cfg.title);
    _ = c.SetProcessDpiAwarenessContext(@ptrFromInt(@as(usize, @bitCast(@as(isize, -4)))));

    const instance = c.GetModuleHandleW(null);
    var wc = std.mem.zeroes(c.WNDCLASSEXW);
    wc.cbSize = @sizeOf(c.WNDCLASSEXW);
    wc.lpfnWndProc = wndProc;
    wc.hInstance = instance;
    wc.hCursor = LoadCursorW(null, 32513);
    wc.lpszClassName = L("zterm");
    if (c.RegisterClassExW(&wc) == 0) return error.RegisterClass;
    const style: c.DWORD = @intCast(c.WS_OVERLAPPEDWINDOW);
    const hwnd = c.CreateWindowExW(0, wc.lpszClassName, title.ptr, style, c.CW_USEDEFAULT, c.CW_USEDEFAULT, 800, 600, null, null, instance, null);
    if (hwnd == null) return error.CreateWindow;
    var dark: c.WINBOOL = 1;
    _ = c.DwmSetWindowAttribute(hwnd, 20, &dark, @sizeOf(c.WINBOOL));
    if (cfg.modules.appearance.enabled and (cfg.blur or cfg.opacity < 1.0)) {
        // Windows 11 DWMWA_SYSTEMBACKDROP_TYPE (38): 3 = Acrylic, 2 = Mica.
        var backdrop: c_int = if (cfg.blur) 3 else 2;
        _ = c.DwmSetWindowAttribute(hwnd, 38, &backdrop, @sizeOf(c_int));
    }

    const dpi = c.GetDpiForWindow(hwnd);
    const font = try Font.initEx(gpa, cfg.font_family, cfg.font_bold, cfg.font_italic, cfg.font_bold_italic, fontPixels(cfg.font_size, dpi), cfg.font_offset_x, cfg.font_offset_y);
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

    _ = c.SetEnvironmentVariableW(L("COLORTERM"), L("truecolor"));
    _ = c.SetEnvironmentVariableW(L("TERM_PROGRAM"), L("zterm"));
    for (cfg.env) |e| {
        const name = try std.unicode.utf8ToUtf16LeAllocZ(gpa, e[0]);
        const value = try std.unicode.utf8ToUtf16LeAllocZ(gpa, e[1]);
        _ = c.SetEnvironmentVariableW(name.ptr, value.ptr);
    }
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var own: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |a| try own.append(init.arena.allocator(), a);
    const command = if (own.items.len > 0) own.items else cfg.shell;
    app = .{
        .gpa = gpa,
        .state = try appmod.State.init(gpa, cfg),
        .cfg_arena = arena,
        .cfg_path = path,
        .cfg_time = config.modified(sys, path),
        .sys = sys,
        .hwnd = hwnd,
        .pty = try Pty.spawn(gpa, init.environ_map, command, cfg.cwd, cfg.cols, cfg.lines),
        .font = font,
        .renderer = .{ .gpa = gpa, .gpu = try Gpu.init(gpa, hwnd, width, height) },
        .wake = c.CreateEventW(null, 0, 0, null),
        .dpi = dpi,
    };
    app.state.term.base_colors = cfg.colors;
    app.state.term.colors = cfg.colors;
    try app.pty.start();
    const h = c.CreateThread(null, 0, App.reader, &app, 0, null);
    if (h == null) return error.Thread;
    app_live = true;
    app.applyOpacity();
    _ = c.ShowWindow(hwnd, if (cfg.start_maximized) c.SW_MAXIMIZE else c.SW_SHOWDEFAULT);
    if (cfg.start_fullscreen) app.toggleFullscreen();
    _ = c.SetTimer(hwnd, 1, cfg.blink_interval, null);
    app.run();
    c.ClosePseudoConsole(app.pty.console);
    c.ExitProcess(0);
}
