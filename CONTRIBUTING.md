# Contributing to zterm

Thanks for helping improve **zterm**!

## Prerequisites

- **Zig 0.17.1** (exact version used in CI)
- **Linux**: `wayland-client`, `wayland-cursor`, `wayland-egl`, `EGL`, `GLESv2`, `xkbcommon`, `freetype`, `fontconfig`, `harfbuzz`, `wayland-scanner`, `wayland-protocols`, and `ncurses` (for `tic`)
- **Windows**: Zig 0.17.1 only (optionally run `zig build openconsole` to bundle the latest `OpenConsole.exe` + `conpty.dll`)

## Build & Test

```sh
zig build                 # Debug/default build
zig build -Doptimize=fast # ReleaseFast build
zig build test            # Unit, VT compliance, config validator, IPC, and fuzz tests
```

On Linux, CI also runs static musl test binaries:

```sh
zig build linux
for t in test-core test-input test-config test-render test-app; do
  ./zig-out/bin/"$t"
done
```

On Windows, validate PowerShell script syntax before committing script changes:

```powershell
Get-ChildItem extra\shell-integration\zterm.ps1, scripts\*.ps1 | ForEach-Object {
    $errs = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$errs)
    if ($errs.Count -gt 0) { throw "Syntax errors in $($_.FullName): $errs" }
}
```

## Benchmarks & Soak Scripts

| Script | Purpose |
|---|---|
| `scripts/bench-vs-foot.sh` | Throughput & CPU vs `foot` under headless `cage` |
| `scripts/bench-startup.sh` | Time to shell start and first frame |
| `scripts/bench-latency.sh` | Key-to-frame latency (`p50`/`p95`/`p99`) |
| `scripts/bench-power.sh` | SHM vs GPU power draw (Intel RAPL) |
| `scripts/bench-regression.sh` | Automated 24-metric regression check |
| `scripts/soak-test.sh` | Long-running Linux RSS/FD/zombie/latency soak |
| `scripts/bench-win.ps1` | Windows OpenConsole vs ConHost throughput |
| `scripts/soak-win.ps1` | Windows OpenGL / Vulkan soak + validation check |

## Code Organization

- `src/core/` — Platform-agnostic VT parser, terminal state, grid/scrollback, search, selection, URL/hints, Kitty/Sixel/PNG, TOML, regex.
- `src/render/` — Frame builder, row caching, boxdraw/Powerline, ZWJ cluster cache, scrollbar, overlays.
- `src/input/` — Key encoding, bindings, mode filters, Kitty keyboard protocol, mouse.
- `src/config/` — Config parser, validator, themes, profiles, `[modules]` registry.
- `src/app/` — App state, `mux`, `palette_ui`, `config_editor`, `session`, QuickSelect.
- `src/vk/` — Shared Vulkan 1.0 renderer and SPIR-V shaders.
- `src/linux/` — Wayland frontend, `wl_shm`, EGL/GLES2, Vulkan integration, `FontCache`, PTY, Unix IPC, `zterm-client`.
- `src/win/` & `src/main.zig` — Win32 frontend, OpenGL 3.3 Core, DirectWrite, OpenConsole/ConPTY, Named Pipe IPC, `zterm-client`.

## Pull Request Guidelines

- Keep PRs focused and small; add regression tests alongside bug fixes (`src/core/vt_compliance_tests.zig`, `src/core/fuzz_tests.zig`, or the affected module).
- Make sure `zig build test` passes cleanly.
- Update `docs/CONFIG.md`, `docs/zterm.example.toml`, and `src/config/validate.zig` whenever adding or changing configuration keys.
- Avoid committing generated files (`dist/`, `zig-out/`, `.zig-cache/`).
