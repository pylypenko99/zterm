<p align="center">
  <img src="extra/zterm.svg" alt="zterm logo" width="88" />
</p>

<h1 align="center">zterm</h1>

<p align="center">
  Fast, modular, GPU-accelerated terminal emulator written in Zig for <strong>Linux (Wayland)</strong> and <strong>Windows</strong>.
</p>

<p align="center">
  <strong>English</strong> · <a href="README.uk.md">Українська</a>
</p>

<p align="center">
  <a href="https://github.com/pylypenko99/zterm/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/pylypenko99/zterm/ci.yml?branch=main&style=flat-square&label=CI" alt="CI" /></a>
  <a href="https://github.com/pylypenko99/zterm/releases/latest"><img src="https://img.shields.io/github/v/release/pylypenko99/zterm?style=flat-square&color=89b4fa" alt="Release" /></a>
  <a href="https://ziglang.org/"><img src="https://img.shields.io/badge/Zig-0.17.1-f7a41d?style=flat-square&logo=zig&logoColor=white" alt="Zig 0.17.1" /></a>
  <img src="https://img.shields.io/badge/OS-Linux%20(Wayland)%20%7C%20Windows-a6e3a1?style=flat-square" alt="OS: Linux (Wayland) | Windows" />
  <a href="LICENSE"><img src="https://img.shields.io/github/license/pylypenko99/zterm?style=flat-square" alt="MIT License" /></a>
</p>

<p align="center">
  <img src="docs/media/hero.gif" alt="zterm showcase: ligatures, ZWJ emoji, Kitty/Sixel graphics, splits, themes, and ConfigEditor" width="840" />
</p>

<p align="center">
  <a href="docs/INSTALL.md">Install</a> ·
  <a href="docs/FEATURES.md">Visual Feature Guide</a> ·
  <a href="docs/CONFIG.md">Configuration</a> ·
  <a href="docs/SHELL-INTEGRATION.md">Shell Integration</a> ·
  <a href="CHANGELOG.md">Changelog</a> ·
  <a href="PLAN.md">Roadmap</a>
</p>

---

## Highlights

- **Built for speed** — SIMD VT parser, L2-hot ring buffer grid, incremental row caching, coalesced frame pacing, shared `FontCache` in `--server`, and a static libc-free **`zterm-client`** (`1.49 ms` to shell start).
- **23 independent modules** — toggle features via `[modules.<name>]` in `zterm.toml`, switch `full` / `minimal` presets, or flip them live with `zterm msg module <name> on|off|toggle`.
- **Graphics & typography** — Kitty Graphics Protocol (RGB/RGBA/PNG/crop) and Sixel, pixel-crisp BoxDraw and Powerline glyphs, HarfBuzz / DirectWrite ligatures, color & ZWJ emoji, plus configurable antialiasing, hinting, thickness, contrast, and gamma blending.
- **Built-in multiplexer & workflow tools** — tabs and split panes (`mux`), unfocused pane dimming, broadcast input (`Ctrl+Alt+B`), Command Palette (`Ctrl+Shift+P`), regex search (`Ctrl+Shift+F`), Vi mode (`Ctrl+Shift+Space`), clickable URLs & QuickSelect (`Ctrl+Shift+U`), persistent named sessions, paste guard, and an in-app **`ConfigEditor`** (`Ctrl+,`).
- **Native Wayland & Windows parity** — Linux supports `wl_shm`, **EGL/GLES2 (default)**, and **Vulkan 1.0** (`--renderer=opengl|vulkan|shm|gpu|auto`), backdrop blur (`ext-background-effect-v1`), fractional scaling, IME (`zwp_text_input_v3`), drag-and-drop, primary selection, and portal auto-theme. Windows supports **OpenGL 3.3 Core (default)**, shared **Vulkan 1.0**, bundled **OpenConsole**, Named Pipe IPC (`--server`/`--client`/`--attach`/`zterm msg`), cursor-anchored IME, COLR/ZWJ emoji, auto-theme (`AppsUseLightTheme`), notifications, and taskbar progress (`OSC 9;4`).
- **Modern VT & shell standards** — `OSC 7/8/9/52` (read & write)`/99/133/777`, `CSI ?2026` (sync), `CSI ?2027` (grapheme clusters), `CSI ?2031` (color-scheme reporting), `CSI ?2048` (in-band resize), Kitty keyboard protocol, custom `terminfo` (`zterm` / `zterm-direct`), and ready-to-use `bash`, `zsh`, `fish`, and `PowerShell` shell integration scripts.

> `zterm` manages its own configuration (`~/.config/zterm/zterm.toml` on Linux, `%APPDATA%\zterm\zterm.toml` on Windows) generated on first launch. Alacritty-style keys are recognized, while other terminals' config files are never read. See [docs/zterm.example.toml](docs/zterm.example.toml) and [docs/CONFIG.md](docs/CONFIG.md).

## Quick Install

See [docs/INSTALL.md](docs/INSTALL.md) for checksum verification, Start Menu shortcuts, systemd service setup, and troubleshooting.

**Windows 10/11 (PowerShell)**

```powershell
$ver  = '0.1.3'
$dest = "$env:LOCALAPPDATA\Programs\zterm"
$zip  = "$env:TEMP\zterm-$ver.zip"
Invoke-WebRequest "https://github.com/pylypenko99/zterm/releases/download/v$ver/zterm-$ver-windows-x86_64.zip" -OutFile $zip
Expand-Archive $zip -DestinationPath $env:TEMP -Force
New-Item -ItemType Directory -Force $dest | Out-Null
Copy-Item "$env:TEMP\zterm-$ver-windows-x86_64\*" $dest -Recurse -Force
```

> Keep `OpenConsole.exe` and `conpty.dll` next to `zterm.exe` for 10–25× faster output than inbox ConHost.

**Linux x86_64 (Wayland)**

```sh
ver=0.1.3
curl -LO "https://github.com/pylypenko99/zterm/releases/download/v$ver/zterm-$ver-linux-x86_64.tar.gz"
tar xzf "zterm-$ver-linux-x86_64.tar.gz"
cd "zterm-$ver-linux-x86_64" && ./install.sh
```

**Arch Linux (AUR)**

```sh
paru -S zterm-git                               # or: cd aur && makepkg -si
systemctl --user enable --now zterm-server.service   # optional daemon with shared FontCache
```

## Usage & IPC

```sh
zterm                                    # launch default shell (ZTERM_SHELL -> config -> $SHELL / pwsh)
zterm --shell=/usr/bin/fish              # override shell
zterm -d ~/Projects --profile=dev        # working directory and profile
zterm --renderer=vulkan --theme=auto     # pick renderer backend & follow OS theme
zterm --opacity=0.9 --blur               # transparency and backdrop blur
zterm --server                           # background daemon with shared FontCache
zterm-client -d ~/Projects               # instant new window (libc-free on Linux)
zterm settings                           # open graphical ConfigEditor (or Ctrl+,)
zterm --check-config                     # validate config and imports
zterm msg modules                        # list status of all 23 modules
zterm msg module scrollbar on            # toggle a module live
zterm msg broadcast toggle               # broadcast input across tab panes
```

## Benchmarks & Reliability

### Linux (headless `cage`, Intel Core i7-8550U, December 2026)

| Metric | `zterm` | `foot 1.28.0 +pgo` |
|---|---:|---:|
| `ascii` (16 MiB, DSR) | **80.39 MiB/s** | 61.39 MiB/s |
| `short` (16 MiB, DSR) | **11.64 MiB/s** (−35% CPU) | 11.42 MiB/s |
| `sgr` (16 MiB, DSR) | **116.10 MiB/s** | 92.95 MiB/s |
| `cyrillic` (16 MiB, DSR) | **70.01 MiB/s** | 37.63 MiB/s |
| `cjk` (16 MiB, DSR) | **48.04 MiB/s** | 36.64 MiB/s |
| `cursor` (16 MiB, DSR) | **122.89 MiB/s** | 116.85 MiB/s |
| `scroll_region` (16 MiB, DSR) | **46.22 MiB/s** | 35.33 MiB/s |
| Startup (standalone → shell) | **3.03 ms** | 20.28 ms |
| Startup (client → shell) | **1.49 ms** | 1.66 ms |

### Windows 11 (Ryzen 7 9700X, RX 6800 XT, December 2026, DSR barrier)

| Payload | `zterm` OpenGL + OpenConsole 1.25 | `zterm` Vulkan + OpenConsole 1.25 | `zterm` OpenGL + inbox ConHost |
|---|---:|---:|---:|
| `plain` (6 MiB) | **23.0 ms (262.3 MiB/s)** | **22.9 ms (263.2 MiB/s)** | 246.3 ms (24.5 MiB/s) |
| `sgr` (3.1 MiB) | **27.5 ms (113.4 MiB/s)** | **27.8 ms (112.4 MiB/s)** | 188.8 ms (16.5 MiB/s) |
| `short` (1 MiB) | **41.0 ms (25.1 MiB/s)** | **40.1 ms (25.8 MiB/s)** | 1044.9 ms (1.0 MiB/s) |

### Stress, Validation & Visual Parity

- **2-hour Linux soak** (`scripts/soak-test.sh`): `Verdict: PASS` (~2.16M lines, `FDs 18 → 18`, `zombies = 0`, `RSS +1.63 MiB`).
- **Windows `ReleaseSafe` chaos stress** (256 KiB `os.urandom`, 69 KiB hostile VT/SGR/Kitty/Sixel, 1 MiB single line, 5,000 combining marks, 256 KiB OSC/DCS/APC + ST, rapid extreme resizes + concurrent IPC): `exit = 0` on both OpenGL and Vulkan with `VK_LAYER_KHRONOS_validation` (**0 validation errors**).
- **OpenGL vs Vulkan pixel parity** (800×528 golden scene with TrueColor, 5 underline styles, ligatures, Cyrillic/CJK, ZWJ emoji, boxdraw/Powerline, Kitty/Sixel, split dimming, Command Palette): **`0 / 416,000`** interior pixel differences.

Reproduce locally:

```sh
./scripts/bench-vs-foot.sh --mb=16 --runs=3
./scripts/bench-startup.sh --runs=7
./scripts/bench-latency.sh
./scripts/bench-power.sh --runs=3
./scripts/bench-regression.sh
./scripts/soak-test.sh --duration=2h
```

## Build from Source

Requires **Zig 0.17.1**. On Linux, install dev packages for `wayland`, `wayland-protocols`, `EGL`, `GLESv2`, `xkbcommon`, `freetype`, `fontconfig`, `harfbuzz`, and `ncurses` (for `tic`).

```sh
zig build                          # build zterm, zterm-client, zterm-bench
zig build test                     # run unit, compliance, and fuzz tests
zig build linux                    # PTY bench, static musl tests, and Vulkan check
zig build openconsole              # (Windows) download latest OpenConsole into zig-out/bin
zig build -Dtarget=x86_64-windows  # cross-compile Windows binaries
```

Release archives are built automatically by `.github/workflows/release.yml` for `v*` tags, or locally:

```sh
./scripts/package-linux.sh         # dist/zterm-<ver>-linux-<arch>.tar.gz + .sha256
./scripts/package-windows.ps1      # dist/zterm-<ver>-windows-x86_64.zip + .sha256
```

## Architecture

| Module | Responsibility |
|---|---|
| `src/core` | VT parser, grid & scrollback, search, selection, URL/hints, Kitty/Sixel/PNG, TOML, `CSI ?2027/?2048` |
| `src/render` | Frame builder, incremental row cache, boxdraw + Powerline, ZWJ cluster cache, scrollbar, overlays |
| `src/input` | Key encoding, bindings, mode filters, Kitty keyboard protocol, mouse |
| `src/config` | `zterm.toml` / `alacritty.toml` parser, validator, themes, profiles, `[modules]` registry |
| `src/app` | App state, `mux` (tabs/splits), `palette_ui`, `config_editor`, `session`, QuickSelect, DnD URI |
| `src/vk` | Shared Vulkan 1.0 backend (`VK_KHR_win32_surface` + `VK_KHR_wayland_surface`) and SPIR-V shaders |
| `src/linux` | Wayland, `wl_shm` + EGL/GLES2 + Vulkan, FreeType/fontconfig/HarfBuzz `FontCache`, PTY, IPC, `zterm-client`, `portal_theme` |
| `src/win` | OpenGL 3.3 Core, DirectWrite (COLR/ZWJ/ligatures), OpenConsole/ConPTY, Named Pipe IPC, `zterm-client`, notifications/taskbar |
| `src/main.zig` | Win32 frontend (multi-window `--server`, tabs/splits, `ConfigEditor`, profiles, themes, sessions, DnD, broadcast) |

## Contributing & License

Contributions, bug reports, and feature requests are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) and [CHANGELOG.md](CHANGELOG.md).

Released under the [MIT License](LICENSE).
