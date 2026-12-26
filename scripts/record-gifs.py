#!/usr/bin/env python3
"""Record live visual showcase GIFs of zterm.exe into docs/media/ + a verification contact sheet."""
import argparse
import base64
import ctypes
from ctypes import wintypes
import os
import pathlib
import struct
import subprocess
import sys
import tempfile
import time
import zlib

from PIL import Image, ImageDraw

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
ZTERM_EXE = REPO_ROOT / "zig-out" / "bin" / "zterm.exe"
CLIENT_EXE = REPO_ROOT / "zig-out" / "bin" / "zterm-client.exe"
MEDIA_DIR = REPO_ROOT / "docs" / "media"

user32 = ctypes.windll.user32
gdi32 = ctypes.windll.gdi32
dwmapi = ctypes.windll.dwmapi
kernel32 = ctypes.windll.kernel32

try:
    user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
except Exception:
    pass

# --- Win32 constants & structs ---
PW_RENDERFULLCONTENT = 2
DWMWA_EXTENDED_FRAME_BOUNDS = 9
BI_RGB = 0
DIB_RGB_COLORS = 0
SRCCOPY = 0x00CC0020

VK_CONTROL = 0x11
VK_SHIFT = 0x10
VK_MENU = 0x12
VK_RETURN = 0x0D
VK_ESCAPE = 0x1B
VK_SPACE = 0x20
VK_DOWN = 0x28
VK_RIGHT = 0x27
VK_LEFT = 0x25
VK_OEM_COMMA = 0xBC

KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_UNICODE = 0x0004
INPUT_KEYBOARD = 1


class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [
        ("biSize", wintypes.DWORD),
        ("biWidth", wintypes.LONG),
        ("biHeight", wintypes.LONG),
        ("biPlanes", wintypes.WORD),
        ("biBitCount", wintypes.WORD),
        ("biCompression", wintypes.DWORD),
        ("biSizeImage", wintypes.DWORD),
        ("biXPelsPerMeter", wintypes.LONG),
        ("biYPelsPerMeter", wintypes.LONG),
        ("biClrUsed", wintypes.DWORD),
        ("biClrImportant", wintypes.DWORD),
    ]


class BITMAPINFO(ctypes.Structure):
    _fields_ = [("bmiHeader", BITMAPINFOHEADER), ("bmiColors", wintypes.DWORD * 3)]


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [
        ("wVk", wintypes.WORD),
        ("wScan", wintypes.WORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ctypes.POINTER(ctypes.c_ulong)),
    ]


class INPUT_UNION(ctypes.Union):
    _fields_ = [("ki", KEYBDINPUT), ("_pad", ctypes.c_byte * 32)]


class INPUT(ctypes.Structure):
    _fields_ = [("type", wintypes.DWORD), ("u", INPUT_UNION)]


user32.SendInput.argtypes = [wintypes.UINT, ctypes.POINTER(INPUT), ctypes.c_int]
user32.SendInput.restype = wintypes.UINT
user32.PrintWindow.argtypes = [wintypes.HWND, wintypes.HDC, wintypes.UINT]
user32.PrintWindow.restype = wintypes.BOOL
user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]
user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
user32.IsWindowVisible.argtypes = [wintypes.HWND]
user32.SetForegroundWindow.argtypes = [wintypes.HWND]
user32.BringWindowToTop.argtypes = [wintypes.HWND]
dwmapi.DwmGetWindowAttribute.argtypes = [wintypes.HWND, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD]

WNDENUMPROC = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)


def find_hwnd_for_pid(pid, timeout=10.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        found = []

        def cb(hwnd, _lp):
            if not user32.IsWindowVisible(hwnd):
                return True
            wpid = wintypes.DWORD(0)
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(wpid))
            if wpid.value == pid:
                rc = wintypes.RECT()
                user32.GetWindowRect(hwnd, ctypes.byref(rc))
                if (rc.right - rc.left) > 200 and (rc.bottom - rc.top) > 150:
                    found.append(hwnd)
            return True

        user32.EnumWindows(WNDENUMPROC(cb), 0)
        if found:
            return found[0]
        time.sleep(0.1)
    raise RuntimeError(f"Window for PID {pid} not found within {timeout}s")


def get_window_frame_rect(hwnd):
    wr = wintypes.RECT()
    user32.GetWindowRect(hwnd, ctypes.byref(wr))
    er = wintypes.RECT()
    hr = dwmapi.DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, ctypes.byref(er), ctypes.sizeof(er))
    if hr == 0 and (er.right > er.left) and (er.bottom > er.top):
        return wr, er
    return wr, wr


def capture_hwnd(hwnd) -> Image.Image:
    wr, er = get_window_frame_rect(hwnd)
    ww = max(1, wr.right - wr.left)
    wh = max(1, wr.bottom - wr.top)

    hdc_win = user32.GetWindowDC(hwnd)
    hdc_mem = gdi32.CreateCompatibleDC(hdc_win)
    hbmp = gdi32.CreateCompatibleBitmap(hdc_win, ww, wh)
    old = gdi32.SelectObject(hdc_mem, hbmp)

    ok = user32.PrintWindow(hwnd, hdc_mem, PW_RENDERFULLCONTENT)
    if not ok:
        user32.PrintWindow(hwnd, hdc_mem, 0)

    bmi = BITMAPINFO()
    bmi.bmiHeader.biSize = ctypes.sizeof(BITMAPINFOHEADER)
    bmi.bmiHeader.biWidth = ww
    bmi.bmiHeader.biHeight = -wh  # top-down
    bmi.bmiHeader.biPlanes = 1
    bmi.bmiHeader.biBitCount = 32
    bmi.bmiHeader.biCompression = BI_RGB
    buf = ctypes.create_string_buffer(ww * wh * 4)
    gdi32.GetDIBits(hdc_mem, hbmp, 0, wh, buf, ctypes.byref(bmi), DIB_RGB_COLORS)

    gdi32.SelectObject(hdc_mem, old)
    gdi32.DeleteObject(hbmp)
    gdi32.DeleteDC(hdc_mem)
    user32.ReleaseDC(hwnd, hdc_win)

    img = Image.frombuffer("RGBA", (ww, wh), buf, "raw", "BGRA", 0, 1).convert("RGB")
    # Crop invisible Win11 resize borders to extended DWM frame bounds
    cx0 = max(0, er.left - wr.left)
    cy0 = max(0, er.top - wr.top)
    cx1 = min(ww, er.right - wr.left)
    cy1 = min(wh, er.bottom - wr.top)
    if cx1 > cx0 + 100 and cy1 > cy0 + 100:
        img = img.crop((cx0, cy0, cx1, cy1))

    # Fallback to screen BitBlt if PrintWindow returned a completely black frame
    extrema = img.getextrema()
    if all(hi <= 2 for _, hi in extrema):
        sw = max(1, er.right - er.left)
        sh = max(1, er.bottom - er.top)
        hdc_scr = user32.GetDC(None)
        hdc_m2 = gdi32.CreateCompatibleDC(hdc_scr)
        hb2 = gdi32.CreateCompatibleBitmap(hdc_scr, sw, sh)
        old2 = gdi32.SelectObject(hdc_m2, hb2)
        gdi32.BitBlt(hdc_m2, 0, 0, sw, sh, hdc_scr, er.left, er.top, SRCCOPY)
        bmi2 = BITMAPINFO()
        bmi2.bmiHeader.biSize = ctypes.sizeof(BITMAPINFOHEADER)
        bmi2.bmiHeader.biWidth = sw
        bmi2.bmiHeader.biHeight = -sh
        bmi2.bmiHeader.biPlanes = 1
        bmi2.bmiHeader.biBitCount = 32
        bmi2.bmiHeader.biCompression = BI_RGB
        buf2 = ctypes.create_string_buffer(sw * sh * 4)
        gdi32.GetDIBits(hdc_m2, hb2, 0, sh, buf2, ctypes.byref(bmi2), DIB_RGB_COLORS)
        gdi32.SelectObject(hdc_m2, old2)
        gdi32.DeleteObject(hb2)
        gdi32.DeleteDC(hdc_m2)
        user32.ReleaseDC(None, hdc_scr)
        img = Image.frombuffer("RGBA", (sw, sh), buf2, "raw", "BGRA", 0, 1).convert("RGB")
    return img


def send_key(vk, up=False):
    inp = INPUT(type=INPUT_KEYBOARD)
    inp.u.ki = KEYBDINPUT(wVk=vk, wScan=0, dwFlags=KEYEVENTF_KEYUP if up else 0, time=0, dwExtraInfo=None)
    user32.SendInput(1, ctypes.byref(inp), ctypes.sizeof(INPUT))


def focus_hwnd(hwnd):
    user32.BringWindowToTop(hwnd)
    user32.SetForegroundWindow(hwnd)
    time.sleep(0.15)


def tap_combo(hwnd, mods, vk, hold=0.04, after=0.18):
    focus_hwnd(hwnd)
    for m in mods:
        send_key(m, up=False)
        time.sleep(0.015)
    send_key(vk, up=False)
    time.sleep(hold)
    send_key(vk, up=True)
    for m in reversed(mods):
        time.sleep(0.015)
        send_key(m, up=True)
    time.sleep(after)


def type_ascii(hwnd, text, delay=0.04):
    focus_hwnd(hwnd)
    for ch in text:
        code = ord(ch)
        down = INPUT(type=INPUT_KEYBOARD)
        down.u.ki = KEYBDINPUT(wVk=0, wScan=code, dwFlags=KEYEVENTF_UNICODE, time=0, dwExtraInfo=None)
        up = INPUT(type=INPUT_KEYBOARD)
        up.u.ki = KEYBDINPUT(wVk=0, wScan=code, dwFlags=KEYEVENTF_UNICODE | KEYEVENTF_KEYUP, time=0, dwExtraInfo=None)
        user32.SendInput(1, ctypes.byref(down), ctypes.sizeof(INPUT))
        time.sleep(0.015)
        user32.SendInput(1, ctypes.byref(up), ctypes.sizeof(INPUT))
        time.sleep(delay)


def make_png_bytes(w, h, fn):
    rows = bytearray()
    for y in range(h):
        rows.append(0)
        for x in range(w):
            rows.extend(fn(x, y))

    def chunk(tag, data):
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    idat = zlib.compress(bytes(rows), 9)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


DEMO_HELPER_PY = r'''
import base64, os, struct, sys, time, zlib

def w(s):
    if isinstance(s, str):
        s = s.encode("utf-8")
    sys.stdout.buffer.write(s)
    sys.stdout.buffer.flush()

def make_png(wd, ht, fn):
    rows = bytearray()
    for y in range(ht):
        rows.append(0)
        for x in range(wd):
            rows.extend(fn(x, y))
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", wd, ht, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b"")

def kitty_rgba(img_id, wd, ht, pixels, c_cols=16, r_rows=6):
    b64 = base64.b64encode(pixels).decode("ascii")
    w(f"\x1b_Ga=T,f=32,s={wd},v={ht},i={img_id},c={c_cols},r={r_rows},q=2;{b64}\x1b\\")

def kitty_png(img_id, png_bytes, c_cols=16, r_rows=6):
    b64 = base64.b64encode(png_bytes).decode("ascii")
    w(f"\x1b_Ga=T,f=100,i={img_id},c={c_cols},r={r_rows},q=2;{b64}\x1b\\")

def sixel_bands(cols=240, rows=96):
    # Clean 4-color gradient Sixel block
    p = "\x1bPq#0;2;54;71;98#1;2;65;89;63#2;2;98;64;50#3;2;95;55;66"
    for band in range(rows // 6):
        color = band % 4
        if band > 0:
            p += "-"
        p += f"#{color}!{cols}~"
    p += "\x1b\\"
    w(p)

def clear():
    w("\x1b[2J\x1b[H")

def banner():
    w("\x1b[38;2;137;180;250m╭──────────────────────────────────────────────────────────────────────────────────╮\x1b[0m\r\n")
    w("\x1b[38;2;137;180;250m│\x1b[0m  \x1b[1;38;2;166;227;161m⚡ zterm 0.1.0\x1b[0m  \x1b[38;2;108;112;134m│\x1b[0m  \x1b[38;2;205;214;244mZig · OpenGL 3.3 / Vulkan 1.0 · OpenConsole 1.25 · Wayland\x1b[0m     \x1b[38;2;137;180;250m│\x1b[0m\r\n")
    w("\x1b[38;2;137;180;250m╰──────────────────────────────────────────────────────────────────────────────────╯\x1b[0m\r\n")

def scene_hero():
    clear()
    w("\x1b[?25l")
    banner()
    w("\r\n")
    w("  \x1b[38;2;137;180;250m❯\x1b[0m \x1b[1mLigatures & ZWJ Emoji\x1b[0m\r\n")
    w("    \x1b[38;2;249;226;175mfn\x1b[0m pipe(x) => x \x1b[38;2;243;139;168m->\x1b[0m filter(a \x1b[38;2;243;139;168m!=\x1b[0m b && c \x1b[38;2;243;139;168m===\x1b[0m d)   🚀 ⚡ 🎨 👩‍💻 👍🏽\r\n\r\n")
    w("  \x1b[38;2;137;180;250m❯\x1b[0m \x1b[1mKitty Graphics Protocol (RGBA / PNG) + Sixel\x1b[0m\r\n")
    rgba = bytearray()
    for y in range(64):
        for x in range(64):
            if y < 32 and x < 32: rgba.extend((137, 180, 250, 255))
            elif y < 32: rgba.extend((166, 227, 161, 255))
            elif x < 32: rgba.extend((249, 226, 175, 255))
            else: rgba.extend((243, 139, 168, 255))
    png = make_png(64, 64, lambda x, y: (137, 180, 250, 255) if ((x // 8) + (y // 8)) % 2 == 0 else (30, 30, 46, 255))
    w("\x1b[10;6H")
    kitty_rgba(10, 64, 64, bytes(rgba), 13, 6)
    w("\x1b[10;29H")
    kitty_png(11, png, 13, 6)
    w("\x1b[10;52H")
    sixel_bands(150, 96)
    w("\x1b[17;6H\x1b[38;2;166;227;161mKitty RGBA\x1b[0m")
    w("\x1b[17;29H\x1b[38;2;137;180;250mKitty PNG\x1b[0m")
    w("\x1b[17;52H\x1b[38;2;203;166;247mSixel DCS\x1b[0m")
    w("\x1b[20;3H\x1b[38;2;137;180;250m❯\x1b[0m \x1b[38;2;166;227;161m262.3 MiB/s\x1b[0m OpenConsole 1.25  \x1b[38;2;108;112;134m•\x1b[0m  \x1b[38;2;249;226;175m1.49 ms\x1b[0m startup  \x1b[38;2;108;112;134m•\x1b[0m  \x1b[38;2;203;166;247m23\x1b[0m modules")
    w("\x1b[22;3H\x1b[38;2;108;112;134mOpenGL 3.3 Core  ·  Vulkan 1.0  ·  Wayland EGL/SHM  ·  Windows ConPTY\x1b[0m")
    time.sleep(120)

def scene_graphics():
    clear()
    w("\x1b[?25l")
    banner()
    w("\r\n")
    w("  \x1b[1;38;2;137;180;250mBoxDraw + Powerline:\x1b[0m  \x1b[38;2;30;30;46;48;2;137;180;250m zterm \x1b[38;2;137;180;250;48;2;166;227;161m\x1b[38;2;30;30;46m main \x1b[38;2;166;227;161;48;2;49;50;68m\x1b[38;2;205;214;244m OpenGL 3.3 \x1b[38;2;49;50;68;49m\x1b[0m\r\n")
    w("  \x1b[1;38;2;166;227;161mLigatures (Cascadia Code):\x1b[0m  ->  =>  !=  ===  <=  >=  ::  <->  !==\r\n")
    w("  \x1b[1;38;2;249;226;175mColor & ZWJ Emoji (COLR):\x1b[0m   🚀  🔥  ⚡  🎨  🛠️  👩‍💻  👍🏽  🇺🇦\r\n\r\n")
    w("  \x1b[38;2;203;166;247mInline Graphics (Kitty RGBA + Kitty PNG + Sixel):\x1b[0m\r\n")
    rgba = bytearray()
    for y in range(64):
        for x in range(64):
            if y < 32 and x < 32: rgba.extend((137, 180, 250, 255))
            elif y < 32: rgba.extend((166, 227, 161, 255))
            elif x < 32: rgba.extend((249, 226, 175, 255))
            else: rgba.extend((243, 139, 168, 255))
    png = make_png(64, 64, lambda x, y: (243, 139, 168, 255) if ((x // 8) + (y // 8)) % 2 == 0 else (30, 30, 46, 255))
    w("\x1b[11;6H")
    kitty_rgba(1, 64, 64, bytes(rgba), 13, 6)
    w("\x1b[11;31H")
    kitty_png(2, png, 13, 6)
    w("\x1b[11;56H")
    sixel_bands(150, 96)
    w("\x1b[18;5H\x1b[38;2;137;180;250mKitty RGBA (f=32)\x1b[0m")
    w("\x1b[18;30H\x1b[38;2;243;139;168mKitty PNG (f=100)\x1b[0m")
    w("\x1b[18;56H\x1b[38;2;203;166;247mSixel DCS (Pq)\x1b[0m")
    w("\x1b[21;3H\x1b[38;2;108;112;134mDirectWrite COLR + IDWriteTextAnalyzer ligatures + OpenGL/Vulkan texture cache\x1b[0m")
    time.sleep(120)

def scene_themes():
    clear()
    banner()
    w("\r\n")
    w("  \x1b[1mANSI 16-Color Palette:\x1b[0m\r\n    ")
    for i in range(8):
        w(f"\x1b[4{i}m    \x1b[0m ")
    w("\r\n    ")
    for i in range(8):
        w(f"\x1b[10{i}m    \x1b[0m ")
    w("\r\n\r\n")
    w("  \x1b[34mpub fn\x1b[0m \x1b[32mrenderFrame\x1b[0m(renderer: *Renderer, term: *Terminal) !\x1b[33mvoid\x1b[0m {\r\n")
    w("      \x1b[35mconst\x1b[0m elapsed_ms = \x1b[36m0.42\x1b[0m; \x1b[90m// 262.3 MiB/s OpenConsole 1.25\x1b[0m\r\n")
    w("      \x1b[35mtry\x1b[0m renderer.present(term.colors.bg);\r\n")
    w("      \x1b[31mstd.log.info\x1b[0m(\x1b[32m\"frame ready: {} ms\"\x1b[0m, .{elapsed_ms});\r\n")
    w("  }\r\n\r\n")
    w("  \x1b[36mLive Theme Switch:\x1b[0m  catppuccin-mocha -> tokyo-night -> gruvbox-dark -> nord\r\n")
    w("                      dracula -> catppuccin-latte -> solarized-light\r\n")
    time.sleep(120)

def scene_logs():
    clear()
    banner()
    w("\r\n")
    lines = [
        "\x1b[90m22:41:02\x1b[0m \x1b[32mINFO \x1b[0m server listening on \x1b[34mhttps://github.com/pylypenko99/zterm\x1b[0m",
        "\x1b[90m22:41:03\x1b[0m \x1b[33mWARN \x1b[0m slow frame in \x1b[36msrc/main.zig:42:10\x1b[0m (commit 6d61a05)",
        "\x1b[90m22:41:04\x1b[0m \x1b[31mERROR\x1b[0m timeout connecting to 192.168.1.42:8080 (retry 1/3)",
        "\x1b[90m22:41:05\x1b[0m \x1b[32mINFO \x1b[0m session id 550e8400-e29b-41d4-a716-446655440000 ready",
        "\x1b[90m22:41:06\x1b[0m \x1b[33mWARN \x1b[0m cache miss at \x1b[36msrc/win/font.zig:485:5\x1b[0m (commit b722dcf)",
        "\x1b[90m22:41:07\x1b[0m \x1b[31mERROR\x1b[0m vulkan device lost fallback -> OpenGL 3.3 Core",
        "\x1b[90m22:41:08\x1b[0m \x1b[32mINFO \x1b[0m release archive \x1b[34mhttps://example.com/zterm-0.1.0.zip\x1b[0m",
        "\x1b[90m22:41:09\x1b[0m \x1b[32mINFO \x1b[0m benchmark 262.3 MiB/s DSR barrier OK (5/5 runs)",
        "\x1b[90m22:41:10\x1b[0m \x1b[32mINFO \x1b[0m peer 10.0.0.15 connected via Named Pipe (ZTM1)",
    ]
    for l in lines:
        w("  " + l + "\r\n")
    w("\r\n  \x1b[90mQuickSelect: Ctrl+Shift+U | Search: Ctrl+Shift+F | Palette: Ctrl+Shift+P | Vi: Ctrl+Shift+Space\x1b[0m\r\n")
    time.sleep(120)

def scene_progress():
    clear()
    banner()
    w("\r\n  \x1b[1;38;2;137;180;250m$ zterm-client msg\x1b[0m  (Named Pipe / Unix Socket IPC)\r\n\r\n")
    w("\x1b]133;A\x07\x1b]7;file://HOST/C:/Users/andriy/Projects/zterm\x07")
    w("  \x1b[32m[OSC 133;A/B/C/D]\x1b[0m Shell integration markers active\r\n")
    w("  \x1b[34m[OSC 7]\x1b[0m           CWD: C:\\Users\\andriy\\Projects\\zterm\r\n\r\n")
    for pct in [15, 35, 55, 78, 100]:
        w(f"\x1b]9;4;1;{pct}\x07")
        filled = pct // 5
        bar = "█" * filled + "░" * (20 - filled)
        w(f"\r  \x1b[38;2;166;227;161m[OSC 9;4] Building zterm\x1b[0m  [{bar}] {pct:3d}%  ")
        time.sleep(0.45)
    w("\x1b]9;4;0;0\x07\r\n\r\n  \x1b[1;38;2;166;227;161m✓ Build complete!\x1b[0m\r\n")
    time.sleep(120)

scene = sys.argv[1]
globals()["scene_" + scene]()
'''


class ZtermSession:
    def __init__(self, tmp_dir: pathlib.Path, renderer="opengl"):
        self.tmp_dir = tmp_dir
        self.pipe = f"zterm-gif-{os.getpid()}-{int(time.time() * 1000) % 100000}"
        self.cfg_path = tmp_dir / "demo.toml"
        self.helper_path = tmp_dir / "demo_helper.py"
        self.helper_path.write_text(DEMO_HELPER_PY, encoding="utf-8")
        # Add zig-out/bin to PATH inside child shells so `zterm-client msg ls` works cleanly
        self.orig_path = os.environ.get("PATH", "")
        os.environ["PATH"] = str(ZTERM_EXE.parent) + os.pathsep + self.orig_path
        os.environ["ZTERM_LISTEN_SOCKET"] = f"\\\\.\\pipe\\{self.pipe}"
        # Catppuccin Mocha palette + crisp Cascadia Code font
        self.cfg_path.write_text(f'''
[window]
dimensions = {{ columns = 92, lines = 24 }}
padding = {{ x = 10, y = 8 }}
renderer = "{renderer}"
title = "zterm"

[font]
normal = {{ family = "Cascadia Code" }}
size = 11.5
ligatures = true

[colors.primary]
background = "#1e1e2e"
foreground = "#cdd6f4"

[colors.cursor]
text = "#1e1e2e"
cursor = "#f5e0dc"

[colors.normal]
black = "#45475a"
red = "#f38ba8"
green = "#a6e3a1"
yellow = "#f9e2af"
blue = "#89b4fa"
magenta = "#cba6f7"
cyan = "#94e2d5"
white = "#bac2de"

[colors.bright]
black = "#585b70"
red = "#f38ba8"
green = "#a6e3a1"
yellow = "#f9e2af"
blue = "#89b4fa"
magenta = "#cba6f7"
cyan = "#94e2d5"
white = "#a6adc8"

[modules.mux]
enabled = true
show_tab_bar = "auto"
split_gap = 3
unfocused_split_opacity = 0.72

[modules.scrollbar]
enabled = true
auto_hide = false

[modules.shell_integration]
enabled = true
auto_inject = true
''', encoding="utf-8")

        self.proc = subprocess.Popen(
            [str(ZTERM_EXE), f"--config={self.cfg_path}", f"--server={self.pipe}", f"--renderer={renderer}"],
            cwd=str(REPO_ROOT),
        )
        # Wait for pipe
        for _ in range(50):
            r = subprocess.run([str(CLIENT_EXE), "msg", f"--socket={self.pipe}", "ping"], capture_output=True, text=True)
            if r.returncode == 0 and r.stdout.strip() == "pong":
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("zterm server did not start")

    def msg(self, *args):
        return subprocess.run(
            [str(CLIENT_EXE), "msg", f"--socket={self.pipe}", *args],
            capture_output=True,
            text=True,
            check=False,
        )

    def open_scene(self, scene_name: str):
        self.msg("new-window", "--", sys.executable, str(self.helper_path), scene_name)
        hwnd = find_hwnd_for_pid(self.proc.pid)
        focus_hwnd(hwnd)
        time.sleep(0.55)
        return hwnd

    def close_all_windows(self):
        # Close active windows cleanly via close-pane loop or quit
        pass

    def stop(self):
        os.environ["PATH"] = self.orig_path
        try:
            self.msg("quit")
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()


def save_gif(frames, durations_ms, out_path: pathlib.Path, width=820):
    if not frames:
        raise RuntimeError(f"No frames for {out_path}")
    tmp = out_path.parent / f".tmp_{out_path.stem}"
    tmp.mkdir(parents=True, exist_ok=True)
    try:
        concat_lines = []
        for idx, (im, dur) in enumerate(zip(frames, durations_ms)):
            # Resize once cleanly using LANCZOS to exact target width (even height)
            w0, h0 = im.size
            if w0 > width:
                nh = int(round(h0 * (width / w0) / 2.0)) * 2
                im = im.resize((width, nh), Image.LANCZOS)
            p = tmp / f"f_{idx:03d}.png"
            im.save(p)
            concat_lines.append(f"file '{p.as_posix()}'")
            concat_lines.append(f"duration {max(0.05, dur / 1000.0):.3f}")
        concat_lines.append(f"file '{(tmp / f'f_{len(frames)-1:03d}.png').as_posix()}'")
        list_file = tmp / "list.txt"
        list_file.write_text("\n".join(concat_lines) + "\n", encoding="utf-8")

        palette = tmp / "palette.png"
        subprocess.run(
            ["ffmpeg", "-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", str(list_file),
             "-vf", "palettegen=max_colors=128:stats_mode=diff", str(palette)],
            check=True,
        )
        subprocess.run(
            ["ffmpeg", "-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", str(list_file),
             "-i", str(palette),
             "-lavfi", "paletteuse=dither=sierra2_4a:diff_mode=rectangle",
             "-loop", "0", str(out_path)],
            check=True,
        )
    finally:
        for f in tmp.glob("*"):
            f.unlink(missing_ok=True)
        tmp.rmdir()
    kb = out_path.stat().st_size / 1024
    print(f"Saved {out_path.relative_to(REPO_ROOT)}: {len(frames)} frames, {kb:.1f} KiB")


def record_all(contact_sheet_path: pathlib.Path, test_one=False):
    MEDIA_DIR.mkdir(parents=True, exist_ok=True)
    summary_samples = {}

    def snap(hwnd, frames, durs, ms=700, wait=0.12):
        time.sleep(wait)
        frames.append(capture_hwnd(hwnd))
        durs.append(ms)

    with tempfile.TemporaryDirectory(prefix="zterm-gifs-") as td:
        tmp = pathlib.Path(td)

        if test_one:
            s = ZtermSession(tmp)
            try:
                hwnd = s.open_scene("hero")
                im = capture_hwnd(hwnd)
                im.save(contact_sheet_path)
                print(f"Test capture saved to {contact_sheet_path}: size={im.size}, extrema={im.getextrema()}")
            finally:
                s.stop()
            return

        # 1. graphics-emoji.gif
        s = ZtermSession(tmp)
        try:
            hwnd = s.open_scene("graphics")
            frames, durs = [], []
            snap(hwnd, frames, durs, 1400, 0.4)
            s.msg("set-theme", "tokyo-night")
            snap(hwnd, frames, durs, 1100, 0.25)
            s.msg("set-theme", "gruvbox-dark")
            snap(hwnd, frames, durs, 1100, 0.25)
            s.msg("set-theme", "catppuccin-mocha")
            snap(hwnd, frames, durs, 1200, 0.25)
            save_gif(frames, durs, MEDIA_DIR / "graphics-emoji.gif")
            summary_samples["graphics-emoji"] = [frames[0], frames[1], frames[2]]
        finally:
            s.stop()

        # 2. themes.gif
        s = ZtermSession(tmp)
        try:
            hwnd = s.open_scene("themes")
            frames, durs = [], []
            theme_seq = [
                ("catppuccin-mocha", 900),
                ("tokyo-night", 800),
                ("gruvbox-dark", 800),
                ("nord", 800),
                ("dracula", 800),
                ("catppuccin-latte", 900),
                ("solarized-light", 900),
                ("catppuccin-mocha", 900),
            ]
            for idx, (th, ms) in enumerate(theme_seq):
                if idx > 0:
                    s.msg("set-theme", th)
                snap(hwnd, frames, durs, ms, 0.28)
            save_gif(frames, durs, MEDIA_DIR / "themes.gif")
            summary_samples["themes"] = [frames[0], frames[2], frames[5]]
        finally:
            s.stop()

        # 3. mux-tabs-splits.gif (clean text scene so split borders stay razor-sharp)
        s = ZtermSession(tmp)
        try:
            hwnd = s.open_scene("themes")
            frames, durs = [], []
            snap(hwnd, frames, durs, 800, 0.35)
            s.msg("split", "horizontal")
            snap(hwnd, frames, durs, 700, 0.5)
            s.msg("split", "vertical")
            snap(hwnd, frames, durs, 700, 0.5)
            s.msg("new-tab")
            snap(hwnd, frames, durs, 500, 0.5)
            s.msg("rename-tab", "Dev")
            snap(hwnd, frames, durs, 600, 0.3)
            s.msg("pin-tab")
            snap(hwnd, frames, durs, 600, 0.3)
            tap_combo(hwnd, [VK_CONTROL, VK_SHIFT], 0x09, after=0.35)  # Ctrl+Shift+Tab
            s.msg("broadcast", "on")
            snap(hwnd, frames, durs, 700, 0.3)
            s.msg("send-text", "echo broadcast-ok\r")
            snap(hwnd, frames, durs, 1200, 0.5)
            save_gif(frames, durs, MEDIA_DIR / "mux-tabs-splits.gif")
            summary_samples["mux-tabs-splits"] = [frames[1], frames[2], frames[-1]]
        finally:
            s.stop()

        # 4. config-editor.gif (clean background so modal ConfigEditor is 100% crisp)
        s = ZtermSession(tmp)
        try:
            hwnd = s.open_scene("themes")
            frames, durs = [], []
            snap(hwnd, frames, durs, 600, 0.3)
            s.msg("config-editor", "open")
            snap(hwnd, frames, durs, 1100, 0.35)
            for _ in range(3):
                tap_combo(hwnd, [], VK_DOWN, after=0.22)
                snap(hwnd, frames, durs, 650, 0.1)
            tap_combo(hwnd, [], VK_RIGHT, after=0.25)
            snap(hwnd, frames, durs, 900, 0.1)
            for _ in range(2):
                tap_combo(hwnd, [], VK_DOWN, after=0.22)
                snap(hwnd, frames, durs, 650, 0.1)
            s.msg("config-editor", "close")
            snap(hwnd, frames, durs, 800, 0.3)
            save_gif(frames, durs, MEDIA_DIR / "config-editor.gif")
            summary_samples["config-editor"] = [frames[1], frames[4], frames[-1]]
        finally:
            s.stop()

        # 5. search-quickselect-vi.gif
        s = ZtermSession(tmp)
        try:
            hwnd = s.open_scene("logs")
            frames, durs = [], []
            snap(hwnd, frames, durs, 700, 0.35)
            # QuickSelect (Ctrl+Shift+U)
            tap_combo(hwnd, [VK_CONTROL, VK_SHIFT], ord("U"), hold=0.06, after=0.45)
            snap(hwnd, frames, durs, 1300, 0.2)
            tap_combo(hwnd, [], VK_ESCAPE, after=0.25)
            # Regex Search (Ctrl+Shift+F)
            tap_combo(hwnd, [VK_CONTROL, VK_SHIFT], ord("F"), hold=0.06, after=0.35)
            type_ascii(hwnd, "ERROR|WARN", delay=0.05)
            snap(hwnd, frames, durs, 1300, 0.25)
            tap_combo(hwnd, [], VK_ESCAPE, after=0.25)
            # Command Palette (Ctrl+Shift+P)
            tap_combo(hwnd, [VK_CONTROL, VK_SHIFT], ord("P"), hold=0.06, after=0.35)
            type_ascii(hwnd, "split", delay=0.05)
            snap(hwnd, frames, durs, 1300, 0.25)
            tap_combo(hwnd, [], VK_ESCAPE, after=0.25)
            # Vi mode (Ctrl+Shift+Space)
            tap_combo(hwnd, [VK_CONTROL, VK_SHIFT], VK_SPACE, hold=0.06, after=0.3)
            for _ in range(4):
                tap_combo(hwnd, [], ord("K"), after=0.12)
            snap(hwnd, frames, durs, 1000, 0.2)
            save_gif(frames, durs, MEDIA_DIR / "search-quickselect-vi.gif")
            summary_samples["search-quickselect-vi"] = [frames[1], frames[2], frames[3]]
        finally:
            s.stop()

        # 6. ipc-shell-progress.gif
        s = ZtermSession(tmp)
        try:
            hwnd = s.open_scene("progress")
            frames, durs = [], []
            for _ in range(5):
                snap(hwnd, frames, durs, 480, 0.42)
            s.msg("rename-tab", "IPC-Demo")
            s.msg("split", "horizontal")
            snap(hwnd, frames, durs, 700, 0.45)
            s.msg("send-text", "echo OSC133-ready\r")
            snap(hwnd, frames, durs, 900, 0.45)
            s.msg("set-theme", "nord")
            snap(hwnd, frames, durs, 900, 0.35)
            save_gif(frames, durs, MEDIA_DIR / "ipc-shell-progress.gif")
            summary_samples["ipc-shell-progress"] = [frames[1], frames[4], frames[-1]]
        finally:
            s.stop()

        # 7. hero.gif (for README.md top banner — showcases graphics, themes, splits, IPC, ConfigEditor!)
        s = ZtermSession(tmp)
        try:
            hwnd = s.open_scene("hero")
            frames, durs = [], []
            snap(hwnd, frames, durs, 1300, 0.45)
            s.msg("set-theme", "tokyo-night")
            snap(hwnd, frames, durs, 950, 0.28)
            s.msg("set-theme", "gruvbox-dark")
            snap(hwnd, frames, durs, 950, 0.28)
            s.msg("set-theme", "catppuccin-latte")
            snap(hwnd, frames, durs, 950, 0.28)
            s.msg("set-theme", "catppuccin-mocha")
            s.msg("new-tab", sys.executable, str(s.helper_path), "themes")
            snap(hwnd, frames, durs, 650, 0.5)
            s.msg("split", "horizontal")
            snap(hwnd, frames, durs, 700, 0.5)
            s.msg("send-text", "zterm-client msg ls\r")
            snap(hwnd, frames, durs, 1100, 0.55)
            s.msg("config-editor", "open")
            snap(hwnd, frames, durs, 1200, 0.35)
            s.msg("config-editor", "close")
            snap(hwnd, frames, durs, 900, 0.3)
            save_gif(frames, durs, MEDIA_DIR / "hero.gif", width=840)
            summary_samples["hero"] = [frames[0], frames[6], frames[7]]
        finally:
            s.stop()

    # Build verification contact sheet
    tw, th = 320, 200
    names = list(summary_samples.keys())
    sheet = Image.new("RGB", (tw * 3 + 40, (th + 26) * len(names) + 20), (24, 24, 37))
    draw = ImageDraw.Draw(sheet)
    for row_idx, name in enumerate(names):
        y0 = 10 + row_idx * (th + 26)
        draw.text((12, y0), f"{name}.gif", fill=(205, 214, 244))
        for col_idx, fim in enumerate(summary_samples[name][:3]):
            thumb = fim.copy()
            thumb.thumbnail((tw, th), Image.LANCZOS)
            sheet.paste(thumb, (10 + col_idx * (tw + 10), y0 + 18))
    contact_sheet_path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(contact_sheet_path)
    print(f"Contact sheet saved to {contact_sheet_path}")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--contact-sheet", required=True)
    ap.add_argument("--test-one", action="store_true")
    args = ap.parse_args()
    record_all(pathlib.Path(args.contact_sheet), test_one=args.test_one)
