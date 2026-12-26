//! Win32 front end: window, input and the frame loop.
const std = @import("std");
const c = @import("c");
const Terminal = @import("core").terminal.Terminal;
const Parser = @import("core").parser.Parser;
const Pty = @import("win/pty.zig").Pty;
const Font = @import("win/font.zig").Font;
const Gpu = @import("win/gpu.zig").Gpu;
const Renderer = @import("render").RendererFor(Gpu, Font);
const commandLine = @import("win/pty.zig").commandLine;
const input = @import("input");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
extern "user32" fn LoadCursorW(?*anyopaque, usize) callconv(.winapi) c.HCURSOR;

const config = @import("config");
const Config = config.Config;
const Selection = @import("core").selection.Selection;
const Point = @import("core").selection.Point;

const App = struct {
    gpa: std.mem.Allocator,
    cfg: Config,
    /// Owns everything cfg points to.
    cfg_arena: std.heap.ArenaAllocator,
    cfg_path: []const u8,
    cfg_time: ?i96,
    sys: config.System,
    font_size: f32,
    selection: ?Selection = null,
    selecting: bool = false,
    clicks: u32 = 0,
    click_time: c.LONG = 0,
    click_at: c.POINT = .{ .x = 0, .y = 0 },
    /// Button and cell last reported to a program that tracks the mouse.
    held: ?u8 = null,
    reported: [2]usize = .{ 0, 0 },
    hwnd: c.HWND = null,
    term: Terminal,
    parser: Parser,
    pty: Pty,
    font: Font,
    renderer: Renderer,
    /// Guards `term` and `parser`.
    lock: c.SRWLOCK = std.mem.zeroes(c.SRWLOCK),
    /// Set while the UI waits for `lock`, so that the reader steps aside.
    ui_waiting: std.atomic.Value(bool) = .init(false),
    dirty: std.atomic.Value(bool) = .init(true),
    wake: c.HANDLE = null,
    dpi: u32 = 96,
    offset: usize = 0,
    wheel: i32 = 0,
    focused: bool = true,
    cursor_on: bool = true,
    high_surrogate: u16 = 0,
    sync_since: u64 = 0,
    restore: c.WINDOWPLACEMENT = std.mem.zeroes(c.WINDOWPLACEMENT),
    fullscreen: bool = false,
    ready: bool = false,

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
                const g = a.term.screen();
                const before = g.evicted + g.history();
                a.parser.feed(&a.term, data[i..end]);
                // Keep a scrolled-back view on the same text while output arrives.
                const now = a.term.screen();
                if (a.offset > 0 and now == g) {
                    a.offset = @min(a.offset + @as(usize, @intCast(now.evicted + now.history() - before)), now.history());
                }
                a.pty.write(a.term.reply.items);
                a.term.reply.clearRetainingCapacity();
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
        if (a.term.modes.sync) {
            // A program that never ends its update must not freeze the window.
            const now = c.GetTickCount64();
            if (a.sync_since == 0) a.sync_since = now;
            if (now - a.sync_since < 150) {
                a.unlock();
                a.redraw();
                c.Sleep(1);
                return;
            }
        } else a.sync_since = 0;

        a.handleEvents();
        const bg = a.term.colors.bg;
        const style = a.term.cursor_style orelse a.cfg.cursor;
        const o = a.origin();

        const built = a.renderer.build(&a.term, &a.font, .{
            .offset = a.offset,
            .focused = a.focused,
            .cursor = style,
            .cursor_on = a.cursor_on or !style.blink,
            .unfocused_hollow = a.cfg.unfocused_hollow,
            .selection = a.selection,
            .pad_x = o.x,
            .pad_y = o.y,
        });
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

    /// Pixel position of the top left cell.
    fn origin(a: *const App) c.POINT {
        var o: c.POINT = .{ .x = a.scaled(a.cfg.pad_x), .y = a.scaled(a.cfg.pad_y) };
        if (a.cfg.dynamic_padding) {
            const used_w: i32 = @intCast(a.term.main.cols * a.font.cell_w);
            const used_h: i32 = @intCast(a.term.main.lines * a.font.cell_h);
            o.x = @max(o.x, @divTrunc(@as(i32, @intCast(a.renderer.gpu.width)) - used_w, 2));
            o.y = @max(o.y, @divTrunc(@as(i32, @intCast(a.renderer.gpu.height)) - used_h, 2));
        }
        return o;
    }

    /// Reacts to things the terminal reported. The caller holds the lock.
    fn handleEvents(a: *App) void {
        const e = a.term.events;
        a.term.events = .{};
        if (e.title and a.cfg.dynamic_title) {
            const w = std.unicode.utf8ToUtf16LeAllocZ(a.gpa, a.term.title.items) catch return;
            defer a.gpa.free(w);
            _ = c.SetWindowTextW(a.hwnd, w.ptr);
        }
        if (e.clipboard_set) a.setClipboard(a.term.clipboard.items);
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
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a.gpa);
        a.acquire();
        const bracketed = a.term.modes.bracketed_paste;
        a.unlock();
        if (bracketed) out.appendSlice(a.gpa, "\x1b[200~") catch return;
        for (text, 0..) |b, i| {
            // ESC is dropped so that pasted text cannot end the bracketed paste early.
            if (b == 0x1b or (b == '\n' and i > 0 and text[i - 1] == '\r')) continue;
            out.append(a.gpa, if (b == '\n') '\r' else b) catch return;
        }
        if (bracketed) out.appendSlice(a.gpa, "\x1b[201~") catch return;
        a.send(out.items);
    }

    /// Sends user input to the shell and returns to the bottom of the scrollback.
    fn send(a: *App, bytes: []const u8) void {
        a.pty.write(bytes);
        a.cursor_on = true;
        a.offset = 0;
        a.selection = null;
        a.redraw();
    }

    fn scroll(a: *App, delta: i64) void {
        a.acquire();
        defer a.unlock();
        const h: i64 = @intCast(a.term.screen().history());
        a.offset = @intCast(std.math.clamp(@as(i64, @intCast(a.offset)) + delta, 0, h));
        a.redraw();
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
            // Stable names for the keys that carry symbols on a US keyboard.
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

    /// Handles bindings and keys that type no text. Returns false to let Windows translate the key.
    fn key(a: *App, vk: u32) bool {
        const k = keyFromVk(vk) orelse return false;
        const mods = heldMods();
        if (a.cfg.action(k, mods)) |act| if (act != .receive_char) {
            a.perform(act);
            return true;
        };
        // Alt+F4 belongs to the system.
        if (mods.alt and vk == c.VK_F4) return false;
        a.acquire();
        const app_cursor = a.term.modes.app_cursor;
        a.unlock();
        var buf: [32]u8 = undefined;
        a.send(input.encodeKey(&buf, k, mods, app_cursor) orelse return false);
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
        var buf: [5]u8 = undefined;
        buf[0] = 0x1b;
        const n = std.unicode.utf8Encode(cp, buf[1..]) catch return;
        a.send(if (alt) buf[0 .. n + 1] else buf[1 .. n + 1]);
    }

    fn perform(a: *App, act: input.Action) void {
        const page: i64 = @intCast(a.term.main.lines);
        switch (act) {
            .none, .receive_char => {},
            .copy => a.copy(),
            .paste => a.paste(),
            .scroll_page_up => a.scroll(page),
            .scroll_page_down => a.scroll(-page),
            .scroll_half_up => a.scroll(@divTrunc(page, 2)),
            .scroll_half_down => a.scroll(-@divTrunc(page, 2)),
            .scroll_line_up => a.scroll(1),
            .scroll_line_down => a.scroll(-1),
            .scroll_top => a.scroll(std.math.maxInt(i32)),
            .scroll_bottom => a.scroll(std.math.minInt(i32)),
            .clear_history => {
                a.acquire();
                a.term.main.clearHistory();
                a.offset = 0;
                a.unlock();
                a.redraw();
            },
            .clear_selection => {
                a.selection = null;
                a.redraw();
            },
            .font_bigger => a.setFontSize(a.font_size + 1),
            .font_smaller => a.setFontSize(a.font_size - 1),
            .font_reset => a.setFontSize(a.cfg.font_size),
            .fullscreen => a.toggleFullscreen(),
            .maximize => _ = c.ShowWindow(a.hwnd, if (c.IsZoomed(a.hwnd) != 0) c.SW_RESTORE else c.SW_MAXIMIZE),
            .minimize => _ = c.ShowWindow(a.hwnd, c.SW_MINIMIZE),
            .new_window => {
                var path: [1024]u16 = undefined;
                const n = c.GetModuleFileNameW(null, &path, path.len);
                if (n == 0 or n == path.len) return;
                const own = std.unicode.utf16LeToUtf8Alloc(a.gpa, path[0..n]) catch return;
                defer a.gpa.free(own);
                a.launch(&.{own});
            },
            .quit => _ = c.DestroyWindow(a.hwnd),
            .chars => |s| a.send(s),
            .command => |argv| a.launch(argv),
        }
    }

    /// Starts a detached process.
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

    fn copy(a: *App) void {
        const s = a.selection orelse return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a.gpa);
        a.acquire();
        const r = s.text(a.gpa, a.term.screen(), &a.term.extras, &out);
        a.unlock();
        r catch return;
        if (out.items.len == 0) return;
        // Windows programs expect CRLF line ends in the clipboard.
        var crlf: std.ArrayList(u8) = .empty;
        defer crlf.deinit(a.gpa);
        for (out.items) |b| {
            if (b == '\n') crlf.append(a.gpa, '\r') catch return;
            crlf.append(a.gpa, b) catch return;
        }
        a.setClipboard(crlf.items);
    }

    /// Cell under a client position, clamped to the grid.
    fn cellAt(a: *const App, x: i32, y: i32) [2]usize {
        const o = a.origin();
        const col = @divFloor(x - o.x, @as(i32, @intCast(a.font.cell_w)));
        const line = @divFloor(y - o.y, @as(i32, @intCast(a.font.cell_h)));
        return .{
            @intCast(std.math.clamp(col, 0, @as(i32, @intCast(a.term.main.cols - 1)))),
            @intCast(std.math.clamp(line, 0, @as(i32, @intCast(a.term.main.lines - 1)))),
        };
    }

    /// Absolute position of a viewport cell. The caller holds the lock.
    fn pointAt(a: *App, at: [2]usize) Point {
        const g = a.term.screen();
        return .{ .row = g.evicted + g.history() - @min(a.offset, g.history()) + at[1], .x = at[0] };
    }

    /// Reports a mouse event to the program. Returns false if it does not track the mouse.
    fn report(a: *App, button: u8, at: [2]usize, kind: input.MouseKind) bool {
        const mods = heldMods();
        if (!input.mouseForProgram(kind, mods)) return false;
        a.acquire();
        const m = a.term.modes;
        a.unlock();
        if (m.mouse == .off) return false;
        if (kind == .motion) {
            if (m.mouse == .click or (m.mouse == .drag and button == 3)) return true;
            if (std.meta.eql(at, a.reported)) return true;
        }
        a.reported = at;
        var buf: [32]u8 = undefined;
        if (input.encodeMouse(&buf, button, at[0], at[1], kind, mods, m.mouse_sgr)) |s| a.pty.write(s);
        return true;
    }
    fn mouse(a: *App, msg: c.UINT, lp: c.LPARAM) void {
        const v: u32 = @truncate(@as(usize, @bitCast(lp)));
        const x: i32 = @as(i16, @bitCast(@as(u16, @truncate(v))));
        const y: i32 = @as(i16, @bitCast(@as(u16, @truncate(v >> 16))));
        const at = a.cellAt(x, y);
        switch (msg) {
            c.WM_LBUTTONDOWN, c.WM_MBUTTONDOWN, c.WM_RBUTTONDOWN => {
                const button: u8 = if (msg == c.WM_LBUTTONDOWN) 0 else if (msg == c.WM_MBUTTONDOWN) 1 else 2;
                _ = c.SetCapture(a.hwnd);
                if (a.report(button, at, .press)) {
                    a.held = button;
                    return;
                }
                if (button == 0) a.selectStart(x, y, at);
            },
            c.WM_LBUTTONUP, c.WM_MBUTTONUP, c.WM_RBUTTONUP => {
                _ = c.ReleaseCapture();
                if (a.held) |b| {
                    a.held = null;
                    _ = a.report(b, at, .release);
                    return;
                }
                if (!a.selecting) return;
                a.selecting = false;
                if (a.selection != null and a.cfg.copy_on_select) a.copy();
            },
            else => {
                if (!a.selecting) {
                    _ = a.report(a.held orelse 3, at, .motion);
                    return;
                }
                // Dragging past an edge scrolls.
                if (y < 0) a.scroll(1);
                if (y >= @as(i32, @intCast(a.renderer.gpu.height))) a.scroll(-1);
                a.acquire();
                defer a.unlock();
                const p = a.pointAt(at);
                if (a.selection) |*s| {
                    s.update(a.term.screen(), p, a.cfg.separators);
                } else {
                    const o = a.pointAt(a.cellAt(a.click_at.x, a.click_at.y));
                    if (std.meta.eql(o, p)) return;
                    const block = down(c.VK_CONTROL);
                    a.selection = .init(a.term.screen(), if (block) .block else .simple, o, a.cfg.separators);
                    a.selection.?.update(a.term.screen(), p, a.cfg.separators);
                }
                a.redraw();
            },
        }
    }

    fn selectStart(a: *App, x: i32, y: i32, at: [2]usize) void {
        const now = c.GetMessageTime();
        const near = @abs(x - a.click_at.x) < 5 and @abs(y - a.click_at.y) < 5;
        const quick = now -% a.click_time < @as(c.LONG, @intCast(c.GetDoubleClickTime()));
        a.clicks = if (near and quick) a.clicks % 3 + 1 else 1;
        a.click_time = now;
        a.click_at = .{ .x = x, .y = y };
        a.selecting = true;
        a.redraw();
        // Opening a link may dispatch window messages, whose handlers take the lock.
        const uri = a.selectAt(at) orelse return;
        defer a.gpa.free(uri);
        a.openLink(uri);
    }

    /// Starts or extends the selection. Returns a copy of the link to open, if one was clicked.
    fn selectAt(a: *App, at: [2]usize) ?[]u8 {
        a.acquire();
        defer a.unlock();
        const p = a.pointAt(at);
        var link: ?[]u8 = null;
        if (down(c.VK_CONTROL) and a.clicks == 1) {
            const g = a.term.screen();
            const cell = g.abs(@intCast(p.row - g.evicted)).cells[p.x];
            if (a.term.linkUri(a.term.extras.get(cell.extra).link)) |uri| link = a.gpa.dupe(u8, uri) catch null;
        }
        if (down(c.VK_SHIFT) and a.selection != null) {
            a.selection.?.update(a.term.screen(), p, a.cfg.separators);
            return link;
        }
        // A single click selects nothing until the mouse moves.
        a.selection = if (a.clicks == 1) null else .init(a.term.screen(), if (a.clicks == 2) .word else .line, p, a.cfg.separators);
        return link;
    }

    /// Opens web links only: a program must not be able to start local files through a link.
    fn openLink(a: *App, uri: []const u8) void {
        for ([_][]const u8{ "https://", "http://", "mailto:" }) |scheme| {
            if (!std.ascii.startsWithIgnoreCase(uri, scheme)) continue;
            const w = std.unicode.utf8ToUtf16LeAllocZ(a.gpa, uri) catch return;
            defer a.gpa.free(w);
            _ = c.ShellExecuteW(a.hwnd, L("open"), w.ptr, null, null, c.SW_SHOWNORMAL);
            return;
        }
    }

    fn wheelMoved(a: *App, delta: i32, lp: c.LPARAM) void {
        a.acquire();
        const m = a.term.modes;
        const alt = a.term.alt_active;
        a.unlock();
        const shift = down(c.VK_SHIFT);
        const tracked = m.mouse != .off and !shift;
        a.wheel += delta * if (tracked) 1 else a.cfg.scroll_multiplier;
        const n = @divTrunc(a.wheel, c.WHEEL_DELTA);
        a.wheel -= n * c.WHEEL_DELTA;
        if (n == 0) return;
        if (tracked) {
            const v: u32 = @truncate(@as(usize, @bitCast(lp)));
            var p: c.POINT = .{ .x = @as(i16, @bitCast(@as(u16, @truncate(v)))), .y = @as(i16, @bitCast(@as(u16, @truncate(v >> 16)))) };
            _ = c.ScreenToClient(a.hwnd, &p);
            for (0..@abs(n)) |_| _ = a.report(if (n > 0) 64 else 65, a.cellAt(p.x, p.y), .press);
        } else if (alt and m.alt_scroll and !shift) {
            for (0..@abs(n)) |_| a.pty.write(if (m.app_cursor) (if (n > 0) "\x1bOA" else "\x1bOB") else if (n > 0) "\x1b[A" else "\x1b[B");
        } else a.scroll(n);
    }

    fn setFontSize(a: *App, size: f32) void {
        a.font_size = std.math.clamp(size, 4, 200);
        a.reloadFont();
        a.resized(a.renderer.gpu.width, a.renderer.gpu.height);
    }

    /// Applies the configuration file again if it changed. A broken file keeps the old settings.
    fn checkConfig(a: *App) void {
        if (!a.cfg.live_reload) return;
        const time = config.modified(a.sys, a.cfg_path);
        if (time == null or time == a.cfg_time) return;
        a.cfg_time = time;
        var arena = std.heap.ArenaAllocator.init(a.gpa);
        const cfg = config.load(arena.allocator(), a.sys, a.cfg_path) catch {
            arena.deinit();
            return;
        };
        const old = a.cfg_arena;
        const size_changed = cfg.font_size != a.cfg.font_size;
        a.cfg = cfg;
        a.cfg_arena = arena;
        if (size_changed) a.font_size = cfg.font_size;
        a.acquire();
        a.term.base_colors = cfg.colors;
        a.term.colors = cfg.colors;
        a.unlock();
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
        const cols = @max(2, (w -| @as(u32, @intCast(a.scaled(a.cfg.pad_x) * 2))) / a.font.cell_w);
        const lines = @max(1, (h -| @as(u32, @intCast(a.scaled(a.cfg.pad_y) * 2))) / a.font.cell_h);
        a.acquire();
        const changed = cols != a.term.main.cols or lines != a.term.main.lines;
        if (changed) {
            a.term.resize(cols, lines) catch {};
            a.selection = null;
            a.offset = @min(a.offset, a.term.screen().history());
        }
        a.unlock();
        if (changed) a.pty.resize(cols, lines);
        a.render();
    }

    fn reloadFont(a: *App) void {
        const f = Font.init(a.gpa, a.cfg.font_family, fontPixels(a.font_size, a.dpi)) catch return;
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
                a.focused = msg == c.WM_SETFOCUS;
                a.acquire();
                const wanted = a.term.modes.focus;
                a.unlock();
                if (wanted) a.pty.write(if (a.focused) "\x1b[I" else "\x1b[O");
                a.redraw();
            },
            c.WM_TIMER => {
                a.checkConfig();
                a.cursor_on = !a.cursor_on;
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
                // Waiting before building the frame keeps input latency to one frame.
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
    const cfg = config.load(arena.allocator(), sys, path) catch Config{};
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

    const dpi = c.GetDpiForWindow(hwnd);
    const font = try Font.init(gpa, cfg.font_family, fontPixels(cfg.font_size, dpi));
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
    // `zterm <command line>` runs that command in place of the default shell.
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var own: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |a| try own.append(init.arena.allocator(), a);
    const command = if (own.items.len > 0) own.items else cfg.shell;
    app = .{
        .gpa = gpa,
        .cfg = cfg,
        .cfg_arena = arena,
        .cfg_path = path,
        .cfg_time = config.modified(sys, path),
        .sys = sys,
        .font_size = cfg.font_size,
        .hwnd = hwnd,
        .term = try Terminal.init(gpa, cfg.cols, cfg.lines, cfg.history),
        .parser = .{ .gpa = gpa },
        .pty = try Pty.spawn(gpa, init.environ_map, command, cfg.cwd, cfg.cols, cfg.lines),
        .font = font,
        .renderer = .{ .gpa = gpa, .gpu = try Gpu.init(gpa, hwnd, width, height) },
        .wake = c.CreateEventW(null, 0, 0, null),
        .dpi = dpi,
    };
    app.term.base_colors = cfg.colors;
    app.term.colors = cfg.colors;
    try app.pty.start();
    const h = c.CreateThread(null, 0, App.reader, &app, 0, null);
    if (h == null) return error.Thread;
    app_live = true;
    _ = c.ShowWindow(hwnd, if (cfg.start_maximized) c.SW_MAXIMIZE else c.SW_SHOWDEFAULT);
    if (cfg.start_fullscreen) app.toggleFullscreen();
    _ = c.SetTimer(hwnd, 1, cfg.blink_interval, null);
    app.run();
    // Closing the console ends its remaining child processes.
    c.ClosePseudoConsole(app.pty.console);
    c.ExitProcess(0);
}
