//! Native Windows shell integration helpers:
//! - OSC 7 `file://` URI decoding to Windows paths
//! - `ITaskbarList3` taskbar progress (`OSC 9;4`)
//! - `Shell_NotifyIconW` balloon/toast notifications (`OSC 9/99/777` & long commands)
const std = @import("std");
const c = @import("c");
const core = @import("core");

const L = std.unicode.utf8ToUtf16LeStringLiteral;

fn guid(a: u32, b: u16, d: u16, e: [8]u8) c.GUID {
    return .{ .Data1 = a, .Data2 = b, .Data3 = d, .Data4 = e };
}

// {56FDF344-FD6D-11D0-958A-006097C9A090}
const CLSID_TaskbarList = guid(0x56fdf344, 0xfd6d, 0x11d0, .{ 0x95, 0x8a, 0x00, 0x60, 0x97, 0xc9, 0xa0, 0x90 });
// {EA1AFB91-9E28-4B86-90E9-9E9F8A5EEFAF}
const IID_ITaskbarList3 = guid(0xea1afb91, 0x9e28, 0x4b86, .{ 0x90, 0xe9, 0x9e, 0x9f, 0x8a, 0x5e, 0xef, 0xaf });

const COINIT_APARTMENTTHREADED: u32 = 0x2;
const CLSCTX_INPROC_SERVER: u32 = 0x1;

const TBPF_NOPROGRESS: u32 = 0x0;
const TBPF_INDETERMINATE: u32 = 0x1;
const TBPF_NORMAL: u32 = 0x2;
const TBPF_ERROR: u32 = 0x4;
const TBPF_PAUSED: u32 = 0x8;

extern "ole32" fn CoInitializeEx(pvReserved: ?*anyopaque, dwCoInit: u32) callconv(.winapi) c.HRESULT;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(
    rclsid: *const c.GUID,
    pUnkOuter: ?*anyopaque,
    dwClsContext: u32,
    riid: *const c.GUID,
    ppv: *?*anyopaque,
) callconv(.winapi) c.HRESULT;

const ITaskbarList3Vtbl = extern struct {
    // IUnknown
    QueryInterface: *const fn (*ITaskbarList3, *const c.GUID, *?*anyopaque) callconv(.winapi) c.HRESULT,
    AddRef: *const fn (*ITaskbarList3) callconv(.winapi) c.ULONG,
    Release: *const fn (*ITaskbarList3) callconv(.winapi) c.ULONG,
    // ITaskbarList
    HrInit: *const fn (*ITaskbarList3) callconv(.winapi) c.HRESULT,
    AddTab: *const fn (*ITaskbarList3, c.HWND) callconv(.winapi) c.HRESULT,
    DeleteTab: *const fn (*ITaskbarList3, c.HWND) callconv(.winapi) c.HRESULT,
    ActivateTab: *const fn (*ITaskbarList3, c.HWND) callconv(.winapi) c.HRESULT,
    SetActiveAlt: *const fn (*ITaskbarList3, c.HWND) callconv(.winapi) c.HRESULT,
    // ITaskbarList2
    MarkFullscreenWindow: *const fn (*ITaskbarList3, c.HWND, c.WINBOOL) callconv(.winapi) c.HRESULT,
    // ITaskbarList3
    SetProgressValue: *const fn (*ITaskbarList3, c.HWND, u64, u64) callconv(.winapi) c.HRESULT,
    SetProgressState: *const fn (*ITaskbarList3, c.HWND, u32) callconv(.winapi) c.HRESULT,
};

const ITaskbarList3 = extern struct {
    lpVtbl: *const ITaskbarList3Vtbl,
};

pub const TaskbarProgress = struct {
    obj: ?*ITaskbarList3 = null,
    com_initialized: bool = false,

    pub fn init() TaskbarProgress {
        var self: TaskbarProgress = .{};
        const co_hr = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
        if (co_hr >= 0) {
            self.com_initialized = true;
        }
        var raw: ?*anyopaque = null;
        if (CoCreateInstance(&CLSID_TaskbarList, null, CLSCTX_INPROC_SERVER, &IID_ITaskbarList3, &raw) >= 0) {
            if (raw) |ptr| {
                const tbl: *ITaskbarList3 = @ptrCast(@alignCast(ptr));
                if (tbl.lpVtbl.HrInit(tbl) >= 0) {
                    self.obj = tbl;
                } else {
                    _ = tbl.lpVtbl.Release(tbl);
                }
            }
        }
        return self;
    }

    pub fn deinit(self: *TaskbarProgress) void {
        if (self.obj) |tbl| {
            _ = tbl.lpVtbl.Release(tbl);
            self.obj = null;
        }
        if (self.com_initialized) {
            CoUninitialize();
            self.com_initialized = false;
        }
    }

    pub fn set(self: *TaskbarProgress, hwnd: c.HWND, prog: core.terminal.Progress) void {
        const tbl = self.obj orelse return;
        const flag: u32 = switch (prog.state) {
            .hidden => TBPF_NOPROGRESS,
            .indeterminate => TBPF_INDETERMINATE,
            .normal => TBPF_NORMAL,
            .@"error" => TBPF_ERROR,
            .paused => TBPF_PAUSED,
        };
        _ = tbl.lpVtbl.SetProgressState(tbl, hwnd, flag);
        switch (prog.state) {
            .normal, .@"error", .paused => {
                _ = tbl.lpVtbl.SetProgressValue(tbl, hwnd, @min(@as(u64, prog.value), 100), 100);
            },
            else => {},
        }
    }
};

/// Encodes UTF-8 `src` into fixed UTF-16LE buffer `dst`, truncating cleanly on codepoint boundaries
/// and always NUL-terminating if `dst.len > 0`.
pub fn copyUtf8ToUtf16Trunc(dst: []u16, src: []const u8) usize {
    if (dst.len == 0) return 0;
    const max_units = dst.len - 1;
    var out: usize = 0;
    var i: usize = 0;
    while (i < src.len and out < max_units) {
        const n = std.unicode.utf8ByteSequenceLength(src[i]) catch {
            dst[out] = '?';
            out += 1;
            i += 1;
            continue;
        };
        if (i + n > src.len) break;
        const cp = std.unicode.utf8Decode(src[i .. i + n]) catch {
            dst[out] = '?';
            out += 1;
            i += 1;
            continue;
        };
        i += n;
        if (cp < 0x10000) {
            dst[out] = @intCast(cp);
            out += 1;
        } else {
            if (out + 2 > max_units) break;
            const v = cp - 0x10000;
            dst[out] = @intCast(0xD800 + (v >> 10));
            dst[out + 1] = @intCast(0xDC00 + (v & 0x3FF));
            out += 2;
        }
    }
    dst[out] = 0;
    return out;
}

pub const Notifier = struct {
    hwnd: c.HWND = null,
    icon: c.HICON = null,
    added: bool = false,
    uid: u32 = 1,

    pub fn init(hwnd: c.HWND, icon: c.HICON) Notifier {
        return .{ .hwnd = hwnd, .icon = icon };
    }

    pub fn notify(self: *Notifier, title: []const u8, body: []const u8, urgency: u8) void {
        if (self.hwnd == null) return;
        var nid = std.mem.zeroes(c.NOTIFYICONDATAW);
        nid.cbSize = @sizeOf(c.NOTIFYICONDATAW);
        nid.hWnd = self.hwnd;
        nid.uID = self.uid;

        if (!self.added) {
            nid.uFlags = c.NIF_ICON | c.NIF_TIP;
            nid.hIcon = self.icon;
            _ = copyUtf8ToUtf16Trunc(&nid.szTip, "zterm");
            if (c.Shell_NotifyIconW(c.NIM_ADD, &nid) != 0) {
                self.added = true;
            } else {
                return;
            }
        }

        nid.uFlags = c.NIF_INFO;
        const safe_title = if (title.len > 0) title else "zterm";
        _ = copyUtf8ToUtf16Trunc(&nid.szInfoTitle, safe_title);
        _ = copyUtf8ToUtf16Trunc(&nid.szInfo, body);
        nid.dwInfoFlags = if (urgency >= 2)
            c.NIIF_ERROR
        else if (urgency == 1)
            c.NIIF_INFO
        else
            c.NIIF_NONE;
        _ = c.Shell_NotifyIconW(c.NIM_MODIFY, &nid);
    }

    pub fn deinit(self: *Notifier) void {
        if (self.added and self.hwnd != null) {
            var nid = std.mem.zeroes(c.NOTIFYICONDATAW);
            nid.cbSize = @sizeOf(c.NOTIFYICONDATAW);
            nid.hWnd = self.hwnd;
            nid.uID = self.uid;
            _ = c.Shell_NotifyIconW(c.NIM_DELETE, &nid);
            self.added = false;
        }
    }
};

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// Decodes an OSC 7 `file://host/C:/path%20name` URI into a Windows path `C:\path name`.
pub fn parseOsc7WindowsPath(gpa: std.mem.Allocator, raw: []const u8) ?[]u8 {
    if (raw.len == 0) return null;
    if (!std.mem.startsWith(u8, raw, "file://")) {
        return gpa.dupe(u8, raw) catch null;
    }
    const after = raw["file://".len..];
    const slash = std.mem.findScalar(u8, after, '/') orelse return null;
    const path_part = after[slash..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < path_part.len) {
        const b = path_part[i];
        if (b == '%' and i + 2 < path_part.len) {
            if (hexVal(path_part[i + 1])) |hi| {
                if (hexVal(path_part[i + 2])) |lo| {
                    const decoded = (hi << 4) | lo;
                    out.append(gpa, if (decoded == '/') '\\' else decoded) catch return null;
                    i += 3;
                    continue;
                }
            }
        }
        out.append(gpa, if (b == '/') '\\' else b) catch return null;
        i += 1;
    }
    if (out.items.len >= 3 and out.items[0] == '\\' and std.ascii.isAlphabetic(out.items[1]) and out.items[2] == ':') {
        std.mem.copyForwards(u8, out.items[0 .. out.items.len - 1], out.items[1..]);
        out.items.len -= 1;
    }
    return out.toOwnedSlice(gpa) catch null;
}

test "parseOsc7WindowsPath decodes drive paths and percent escapes" {
    const gpa = std.testing.allocator;
    const p1 = parseOsc7WindowsPath(gpa, "file://MY-PC/C:/Users/andriy/My%20Projects/zterm").?;
    defer gpa.free(p1);
    try std.testing.expectEqualStrings("C:\\Users\\andriy\\My Projects\\zterm", p1);

    const p2 = parseOsc7WindowsPath(gpa, "file:///D:/work/a%2Bb").?;
    defer gpa.free(p2);
    try std.testing.expectEqualStrings("D:\\work\\a+b", p2);

    const p3 = parseOsc7WindowsPath(gpa, "file://host/C%3A/foo/bar").?;
    defer gpa.free(p3);
    try std.testing.expectEqualStrings("C:\\foo\\bar", p3);

    const p4 = parseOsc7WindowsPath(gpa, "C:\\plain\\dir").?;
    defer gpa.free(p4);
    try std.testing.expectEqualStrings("C:\\plain\\dir", p4);

    try std.testing.expect(parseOsc7WindowsPath(gpa, "file://hostonly") == null);
}

test "copyUtf8ToUtf16Trunc handles ASCII, Unicode, and truncation safely" {
    var buf: [6]u16 = undefined;
    const n1 = copyUtf8ToUtf16Trunc(&buf, "hello world");
    try std.testing.expectEqual(@as(usize, 5), n1);
    try std.testing.expectEqual(@as(u16, 0), buf[5]);
    try std.testing.expectEqualSlices(u16, L("hello"), buf[0..5]);

    // Surrogate pair should not be split in half when only 1 unit remains.
    var sbuf: [4]u16 = undefined;
    const n2 = copyUtf8ToUtf16Trunc(&sbuf, "ab😀");
    try std.testing.expectEqual(@as(usize, 2), n2);
    try std.testing.expectEqual(@as(u16, 0), sbuf[2]);
}

test "TaskbarProgress COM init and deinit lifecycle" {
    var tb = TaskbarProgress.init();
    defer tb.deinit();
    // On headless CI without Explorer taskbar, obj may be null; deinit must stay safe.
}
