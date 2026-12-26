# zterm

Швидкий, модульний термінал на Zig для **Linux (Wayland)** і **Windows (OpenGL 3.3 Core / Vulkan / OpenConsole)**. Сумісний з `alacritty.toml` і додає власну систему модулів (`~/.config/zterm/zterm.toml`).

- Довідник конфігурації: [docs/CONFIG.md](docs/CONFIG.md)
- Приклад конфігу: [docs/zterm.example.toml](docs/zterm.example.toml)
- План і модульна архітектура: [PLAN.md](PLAN.md)

## Можливості

- **Швидкодія**: SIMD VT-парсер, L2-hot кільцевий буфер екрана, інкрементальний кеш рядків, таймер коалесингу кадрів, статичний без-libc **`zterm-client`** (`1,49 мс` до старту оболонки) і спільний `FontCache` у `--server`.
- **Повна модульність**: 23 незалежні модулі (`[modules.<name>]`, включно зі скролбаром `[modules.scrollbar]`), пресети `full` / `minimal` та живе перемикання через `zterm msg module <name> on|off|toggle`.
- **Посилання та QuickSelect**: клікабельні багаторядкові URL та OSC 8 (прямий клік, `Ctrl+Click`, `Ctrl+Shift+O`), QuickSelect (`Ctrl+Shift+U`: URL, шляхи `file:line:col`, git SHA, IP, UUID) і власні regex-правила.
- **Продуктивність**: вкладки й спліти (`mux`), приглушення неактивних сплітів (`unfocused_split_opacity`), **broadcast input** (`Ctrl+Alt+B`), Command Palette (`Ctrl+Shift+P`), пошук із regex (`Ctrl+Shift+F`), Vi-режим (`Ctrl+Shift+Space`), OSC 133 + готові скрипти `extra/shell-integration/{bash,zsh,fish}`, захист від багаторядкової вставки, постійні іменовані сесії та графічний редактор конфігурації (`Ctrl+,` / `zterm settings`).
- **Графіка та типографіка**: Kitty Graphics Protocol + Sixel, Powerline/BoxDraw, HarfBuzz-лігатури, ZWJ/кольорові емодзі (`FT_LOAD_COLOR`), хінтинг/товщина/контрастність/гамма-змішування шрифтів.
- **Wayland і VT-стандарти**: `wl_shm` + опційний `EGL/GLES2` (`--renderer=gpu|auto`), прозорість/розмиття (`ext-background-effect-v1`), `wp-cursor-shape-v1`, `xdg-activation-v1`, `xdg-toplevel-icon-v1`, Drag-and-Drop (`text/uri-list` / `text/plain`), авто-тема (`theme.mode = "auto"` через `org.freedesktop.portal.Settings`), Primary Selection, Fractional Scaling, IME (`zwp_text_input_v3`), `OSC 7/8/9/52/99/133/777`, `CSI ?2026` (sync), **`CSI ?2027`** (Unicode grapheme clustering), `CSI ?2031` (color-scheme reporting), **`CSI ?2048`** (in-band resize), власний `terminfo` (`zterm` / `zterm-direct`).
- **Windows-паритет**: `src/main.zig` підтримує **OpenGL 3.3 Core (за замовчуванням)** + Vulkan 1.0 (`--renderer=opengl|vulkan|auto`), свіжий **OpenConsole** (`zig build openconsole` / `scripts/fetch-openconsole.ps1`, із fallback на вбудований ConHost), **Kitty Graphics & Sixel**, **кольорові емодзі (COLR)** і **лігатури** DirectWrite, `gamma_blending`/`font_contrast`/`opacity_cells`, **IME біля курсора**, авто-тему (`AppsUseLightTheme` + `WM_SETTINGCHANGE`), `pipe_last_output`/`pipe_scrollback`, `hide_mouse_when_typing`, `blink_timeout_sec`, `--latency-log`, повний CLI (`--help`, `--version`, `init-config`, `settings`, `theme`, `--list-profiles`, `-W`, `--history`, `--shell`, `--opacity-cells`), `mux` (вкладки/спліти/zoom/перетягування), `ConfigEditor`, профілі, теми, сесії, скролбар, приглушення сплітів, broadcast input та Drag-and-Drop (`WM_DROPFILES`).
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

Пакет встановлює `zterm`, `zterm-client`, системний конфіг `/etc/xdg/zterm/zterm.toml` (`backup`), completions для bash/fish/zsh, man-сторінки `zterm(1)` і `zterm.toml(5)`, скрипти `shell-integration` (`/usr/share/zterm/shell-integration/`) та `terminfo` (`zterm`, `zterm-direct`).

Ліцензія: [MIT](LICENSE).

## Збірка

Потрібен Zig 0.17.1. На Linux потрібні `wayland-client`, `wayland-cursor`, `wayland-egl`, `EGL`, `GLESv2`, `xkbcommon`, `freetype`, `fontconfig`, `harfbuzz`, `wayland-scanner`, `wayland-protocols` (і `ncurses` для `tic`).

```sh
zig build            # Linux Wayland: zig-out/bin/zterm, zterm-client, zterm-bench
zig build test       # тести спільних і Linux модулів
zig build linux      # бенчмарк PTY і статичні musl-тести
zig build -Dtarget=x86_64-windows   # крос-компіляція Windows (zterm.exe)
```

## Запуск і IPC

```sh
zterm                                   # запускає $SHELL
zterm --shell=/usr/bin/fish             # вибір оболонки
zterm -d ~/Projects --profile=dev       # каталог і профіль
zterm --opacity=0.88 --blur             # прозорість і розмиття
zterm --renderer=auto --theme=auto      # EGL/GLES2 + системна тема
zterm --server                          # фоновий демон зі спільним FontCache
zterm-client -d ~/Projects              # миттєве нове вікно (без libc)
zterm msg modules                       # стан усіх 23 модулів
zterm msg module scrollbar on           # живе перемикання модуля
zterm msg broadcast toggle              # broadcast input у всі панелі вкладки
```

## Заміри та скрипти

У репозиторії є відтворювані скрипти бенчмарків для headless `cage`:

```sh
./scripts/bench-vs-foot.sh --mb=16 --runs=3   # порівняння з foot на 7 тестах (DSR-бар'єр + CPU)
./scripts/bench-startup.sh --runs=7           # час до старту оболонки й першого кадру
./scripts/bench-latency.sh                    # затримка від клавіші до екрана (p50/p95/p99)
./scripts/bench-power.sh --runs=3             # енергоспоживання SHM vs GPU (Intel RAPL)
./scripts/bench-regression.sh                 # автоматизовані регресійні перевірки (24 метрики)
./scripts/soak-test.sh --duration=2h          # багатогодинний soak-тест (RSS/FD/zombies/latency)
```

Linux (headless `cage`, Intel Core i7-8550U, грудень 2026): `zterm` випередив `foot 1.28.0 +pgo` в усіх 7/7 тестах пропускної здатності та CPU (`ascii` 80,39 vs 61,39, `short` 11,64 vs 11,42 з −35% CPU, `sgr` 116,10 vs 92,95, `cyrillic` 70,01 vs 37,63, `cjk` 48,04 vs 36,64, `cursor` 122,89 vs 116,85, `scroll_region` 46,22 vs 35,33 МіБ/с). Старт оболонки: standalone `3,03 мс` (vs `foot` `20,28 мс`), `zterm-client` `1,49 мс` (vs `footclient` `1,66 мс`). 2-годинний soak-тест: **`Verdict: PASS`** (~`2,16 млн` рядків, `FDs 18 -> 18`, `zombies = 0`, `RSS +1,63 МіБ`).

Windows (Ryzen 7 9700X, RX 6800 XT, Windows 11): звичайний текст 6 МіБ — 284 мс (Alacritty 0.17.0: 410 мс), запуск і закриття — 91 мс (Alacritty: 280 мс).

## Будова

| Модуль | Призначення |
|---|---|
| `src/core` | VT-парсер, екран та історія, пошук, виділення, URL/hints, Kitty/Sixel/PNG, TOML, `CSI ?2027/?2048` |
| `src/render` | побудова кадру, інкрементальний кеш рядків, boxdraw + Powerline, скролбар, оверлеї |
| `src/input` | клавіші, прив'язки, mode-фільтри, Kitty keyboard protocol, миша |
| `src/config` | `zterm.toml` / `alacritty.toml`, валідатор, теми, профілі, реєстр `[modules]` (23 модулі) |
| `src/app` | стан застосунку, `mux` (вкладки/спліти), `palette_ui`, `config_editor`, `session`, QuickSelect, DnD URI |
| `src/linux` | Wayland, `wl_shm` + `EGL/GLES2`, FreeType/fontconfig/HarfBuzz `FontCache`, PTY, IPC, `zterm-client`, `portal_theme` |
| `src/win` | OpenGL 3.3 Core, Vulkan, DirectWrite, OpenConsole / ConPTY |
| `src/main.zig` | Win32 фронтенд (вкладки/спліти, `ConfigEditor`, профілі, теми, сесії, DnD, broadcast) |
