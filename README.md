# zterm

Швидкий, модульний термінал на Zig для **Linux (Wayland)** і **Windows (Direct3D 11 / ConPTY)**. Сумісний з `alacritty.toml` і додає власну систему модулів (`~/.config/zterm/zterm.toml`).

- Довідник конфігурації: [docs/CONFIG.md](docs/CONFIG.md)
- Приклад конфігу: [docs/zterm.example.toml](docs/zterm.example.toml)
- План і модульна архітектура: [PLAN.md](PLAN.md)

## Можливості

- **Швидкодія**: SIMD VT-парсер, L2-hot кільцевий буфер екрана, інкрементальний кеш рядків, таймер коалесингу кадрів, спільний `FontCache` у режимі `--server`/`--client`.
- **Повна модульність**: 22 незалежні модулі (`[modules.<name>]`), пресети `full` / `minimal` та живе перемикання через `zterm msg module <name> on|off|toggle`.
- **Посилання та QuickSelect**: клікабельні багаторядкові URL та OSC 8 (прямий клік, `Ctrl+Click`, `Ctrl+Shift+O`), QuickSelect (`Ctrl+Shift+U`: URL, шляхи `file:line:col`, git SHA, IP, UUID).
- **Продуктивність**: вкладки й спліти (`mux`), Command Palette (`Ctrl+Shift+P`), пошук із regex (`Ctrl+Shift+F`), Vi-режим (`Ctrl+Shift+Space`), OSC 133 (стрибки, копіювання/пейджер виводу), захист від багаторядкової вставки.
- **Графіка та типографіка**: Kitty Graphics Protocol + Sixel, Powerline/BoxDraw, HarfBuzz-лігатури, ZWJ/кольорові емодзі (`FT_LOAD_COLOR`).
- **Wayland-інтеграція**: `wl_shm` + опційний `EGL/GLES2` (`--renderer=gpu|auto`), прозорість (`opacity`, `opacity_cells`) і розмиття (`ext-background-effect-v1`), Primary Selection, Fractional Scaling, IME (`zwp_text_input_v3`), desktop-сповіщення (`OSC 9/99/777`), прогрес-бар (`OSC 9;4`), теми dark/light (`CSI ?2031`), IPC (`zterm msg`).
- **Оболонка за замовчуванням**: `ZTERM_SHELL` → `[terminal.shell]` → `$SHELL` → `/bin/sh` (на Windows: `ZTERM_SHELL` → `pwsh.exe` → `powershell.exe`).

## Встановлення (Arch Linux / AUR)

```sh
paru -S zterm-git                               # з AUR (після публікації)
# або локально з репозиторію:
cd aur && makepkg -si
# згенерувати повний конфіг із детальними описами:
zterm init-config
# опційно — фоновий демон зі спільним FontCache:
systemctl --user enable --now zterm-server.service
```

Пакет також встановлює системний конфіг за замовчуванням у `/etc/xdg/zterm/zterm.toml` (`backup`).

Ліцензія: [MIT](LICENSE).

## Збірка

Потрібен Zig 0.17.1. На Linux потрібні `wayland-client`, `wayland-cursor`, `wayland-egl`, `EGL`, `GLESv2`, `xkbcommon`, `freetype`, `fontconfig`, `harfbuzz`, `wayland-scanner`, `wayland-protocols`.

```sh
zig build            # Linux Wayland: zig-out/bin/zterm (+ zterm-bench)
zig build test       # тести спільних модулів (core, input, config, render, app)
zig build bench      # швидкість VT-ядра
zig build linux      # бенчмарк PTY і статичні musl-тести
```

## Запуск і IPC

```sh
zterm                                   # запускає $SHELL
zterm --shell=/usr/bin/fish             # вибір оболонки
zterm --opacity=0.88 --blur             # прозорість і розмиття
zterm --renderer=auto                   # EGL/GLES2 із fallback на wl_shm
zterm --server                          # фоновий демон зі спільним FontCache
zterm --client                          # миттєве нове вікно
zterm msg modules                       # стан усіх 22 модулів
zterm msg module ligatures toggle       # живе перемикання модуля
```

## Заміри та скрипти

У репозиторії є відтворювані скрипти бенчмарків для headless `cage`:

```sh
./scripts/bench-vs-foot.sh --mb=16   # порівняння з foot на 7 тестах (DSR-бар'єр)
./scripts/bench-latency.sh           # замір затримки від клавіші до екрана (p50/p95/p99)
```

Linux (headless `cage`, Intel Core i7-8550U, грудень 2026): `zterm` випередив `foot 1.28.0 +pgo` на всіх 7 end-to-end тестах 16 МіБ (`ascii` 35.4 vs 24.9, `sgr` 53.7 vs 36.1, `cyrillic` 43.2 vs 18.1, `cjk` 24.9 vs 17.6, `cursor` 77.2 vs 70.2, `scroll_region` 22.7 vs 18.1 МіБ/с).

Windows (Ryzen 7 9700X, RX 6800 XT, Windows 11): звичайний текст 6 МіБ — 284 мс (Alacritty 0.17.0: 410 мс), запуск і закриття — 91 мс (Alacritty: 280 мс).

## Будова

| Модуль | Призначення |
|---|---|
| `src/core` | VT-парсер, екран та історія, пошук, виділення, URL/hints, Kitty/Sixel/PNG, TOML |
| `src/render` | побудова кадру, інкрементальний кеш рядків, boxdraw + Powerline, оверлеї |
| `src/input` | клавіші, прив'язки, mode-фільтри, Kitty keyboard protocol, миша |
| `src/config` | `zterm.toml` / `alacritty.toml`, вибір оболонки, реєстр `[modules]` |
| `src/app` | стан застосунку, `mux` (вкладки/спліти), `palette_ui`, QuickSelect, paste guard |
| `src/linux` | Wayland, `wl_shm` + `EGL/GLES2`, FreeType/fontconfig/HarfBuzz `FontCache`, PTY, IPC |
| `src/win` | Direct3D 11, DirectWrite, ConPTY |
| `src/main.zig` | вікно Win32 і цикл повідомлень |
