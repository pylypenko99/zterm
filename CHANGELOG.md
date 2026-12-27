# Changelog

All notable changes to **zterm** are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [0.1.3] - 2026-12-27

### Added
- **Windows IPC**: `zterm msg modules` and `zterm msg module <name> toggle` commands.
- **Clipboard**: `OSC 52` read reply (`?`) on Windows and Linux; default `Ctrl+Insert` copy binding; `selection.save_to_clipboard = true` by default.
- **Testing & QA**:
  - Deterministic adversarial fuzz tests in `src/core/fuzz_tests.zig` (VT parser, terminal, resize, Sixel/PNG/Kitty, TOML, regex, URL/hints/selection), `src/config/validate.zig`, and `src/win/server.zig`.
  - `esctest`-style VT compliance suite and full PNG color-type × filter matrix in `src/core/vt_compliance_tests.zig`.
  - Verified Windows `ReleaseSafe` chaos stress with `VK_LAYER_KHRONOS_validation` (`0` validation errors) and pixel-by-pixel OpenGL vs Vulkan parity (`0 / 416,000` interior diffs).

### Fixed
- **CLI**: Reject unknown flags in `zterm` and `zterm-client`; `--list-profiles` no longer creates `zterm.toml`.
- **Keyboard & IME**: Windows Kitty keyboard repeat (`:2`) and release (`:3`) events (`WM_KEYUP`/`WM_SYSKEYUP` + `lParam` bit 30); live `kitty_keyboard` module toggle gating; Windows IME gated on `modules.ime.enabled`.
- **Vi mode**: `Shift+4` (`$`) works on non-Latin keyboard layouts (including `ua`).
- **Config & Shell integration (Windows)**: `live_config_reload` tracks imported files via `configStamp`; fixed UTF-8 pager in `PipeLastOutput` (`Ctrl+Shift+G`).
- **Sessions (Windows)**: `fx.detach_session` (`Ctrl+Shift+Q`) handling and duplicate `--attach` protection.
- **VT & parser compliance**:
  - `CSI ?6n` (`DECXCPR`) honors `DECOM` origin mode.
  - `DECSTR` (`CSI ! p`) resets pending wrap / grapheme flags, `origin`, and the active screen's saved cursor.
  - `DECALN` (`ESC # 8`) resets scroll margins, `origin`, and pending grapheme flags.
  - `OSC 52` clears the clipboard buffer on invalid base64 decode.
  - ECMA-48 CSI/ESC parser rejects parameters after intermediate bytes and multiple intermediate bytes.

## [0.1.2] - 2026-12-27

### Fixed
- **Linux (Wayland)**: Eliminated hang when pasting text copied from zterm itself; `Ctrl` shortcuts work on non-Latin layouts (including Ukrainian); key repeat stops properly when modifier is released first; unresponsive clipboard owners no longer block zterm indefinitely.
- **Windows**: Retry clipboard open when transiently locked by another application.
- **Both platforms**: Fixed redraw of cropped Kitty images on SHM (Linux) and Vulkan.

## [0.1.1] - 2026-12-26

### Changed
- Switched to zterm's own configuration file (`zterm.toml`) with automatic generation on first launch.

### Fixed
- Fixed graphics layering and Kitty/Sixel auto-assigned ID collision.

## [0.1.0] - 2026-12-26

### Added
- Initial public release of **zterm** for Linux (Wayland) and Windows (OpenGL 3.3 Core / Vulkan 1.0 / OpenConsole).
- 23 independent modules, Kitty Graphics + Sixel, built-in multiplexer (tabs/splits/broadcast), Vi mode, QuickSelect, Command Palette, ConfigEditor, themes, shell integration, and visual showcase GIFs.

[0.1.3]: https://github.com/pylypenko99/zterm/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/pylypenko99/zterm/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/pylypenko99/zterm/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/pylypenko99/zterm/releases/tag/v0.1.0
