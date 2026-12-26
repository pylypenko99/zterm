# zterm

Швидкий, модульний термінал на Zig для **Linux (Wayland)** і **Windows (OpenGL 3.3 Core / Vulkan 1.0 / OpenConsole)**. Має власний конфіг `~/.config/zterm/zterm.toml` (`%APPDATA%\zterm\zterm.toml` на Windows), який створюється автоматично під час першого запуску, і систему модулів; конфіги інших терміналів не читаються (ключі в стилі `alacritty.toml` при цьому розпізнаються).

<p align="center">
  <img src="docs/media/hero.gif" alt="Демонстрація zterm: лігатури, ZWJ-емодзі, Kitty/Sixel графіка, спліти, теми та ConfigEditor" width="840" />
</p>

- **Візуальний гід із GIF для кожної функції**: [docs/FEATURES.md](docs/FEATURES.md)
- Довідник конфігурації: [docs/CONFIG.md](docs/CONFIG.md)
- Приклад конфігу: [docs/zterm.example.toml](docs/zterm.example.toml)
- План і модульна архітектура: [PLAN.md](PLAN.md)

## Можливості

- **Швидкодія**: SIMD VT-парсер, L2-hot кільцевий буфер екрана, інкрементальний кеш рядків, таймер коалесингу кадрів, статичний без-libc **`zterm-client`** (`1,49 мс` до старту оболонки) і спільний `FontCache` у `--server`.
- **Повна модульність**: 23 незалежні модулі (`[modules.<name>]`, включно зі скролбаром `[modules.scrollbar]`), пресети `full` / `minimal` та живе перемикання через `zterm msg module <name> on|off|toggle`.
- **Посилання та QuickSelect**: клікабельні багаторядкові URL та OSC 8 (прямий клік, `Ctrl+Click`, `Ctrl+Shift+O`), QuickSelect (`Ctrl+Shift+U`: URL, шляхи `file:line:col`, git SHA, IP, UUID) і власні regex-правила.
- **Продуктивність**: вкладки й спліти (`mux`), приглушення неактивних сплітів (`unfocused_split_opacity`), **broadcast input** (`Ctrl+Alt+B`), Command Palette (`Ctrl+Shift+P`), пошук із regex (`Ctrl+Shift+F`), Vi-режим (`Ctrl+Shift+Space`), OSC 133/OSC 7 + готові скрипти `extra/shell-integration/{bash,zsh,fish,ps1}`, захист від багаторядкової вставки, постійні іменовані сесії та графічний редактор конфігурації (`Ctrl+,` / `zterm settings`).
- **Графіка та типографіка**: Kitty Graphics Protocol + Sixel, Powerline/BoxDraw, HarfBuzz/DirectWrite-лігатури, ZWJ/кольорові емодзі, хінтинг/товщина/контрастність/гамма-змішування шрифтів.
- **Wayland і VT-стандарти**: `wl_shm`, **`EGL/GLES2` (за замовчуванням)** та опційний **Vulkan 1.0** (`--renderer=opengl|vulkan|shm|gpu|auto`), прозорість/розмиття (`ext-background-effect-v1`), `wp-cursor-shape-v1`, `xdg-activation-v1`, `xdg-toplevel-icon-v1`, Drag-and-Drop (`text/uri-list` / `text/plain`), авто-тема (`theme.mode = "auto"` через `org.freedesktop.portal.Settings`), Primary Selection, Fractional Scaling, IME (`zwp_text_input_v3`), `OSC 7/8/9/52/99/133/777`, `CSI ?2026` (sync), **`CSI ?2027`** (Unicode grapheme clustering), `CSI ?2031` (color-scheme reporting), **`CSI ?2048`** (in-band resize), власний `terminfo` (`zterm` / `zterm-direct`).
- **Windows-паритет**: `src/main.zig` підтримує **OpenGL 3.3 Core (за замовчуванням)** + спільний Vulkan 1.0 (`src/vk/`, `--renderer=opengl|vulkan|auto`), свіжий **OpenConsole** (`zig build openconsole` / `scripts/fetch-openconsole.ps1`, із fallback на вбудований ConHost), **Named Pipe IPC** (`--server`, `--client`, `--attach`, `zterm msg`, консольний **`zterm-client.exe`**), **PowerShell `shell-integration`** (`zterm.ps1` + `auto_inject` + декодування `OSC 7`), іконку застосунку (`extra/zterm.ico`), **Taskbar Progress (`OSC 9;4`)**, сповіщення (`Shell_NotifyIconW`), **Kitty Graphics & Sixel**, **кольорові/ZWJ емодзі (COLR)**, **лігатури** та `antialias`/`hinting`/`thickness`/`contrast`/`gamma_blending`/`opacity_cells` DirectWrite, **IME біля курсора**, авто-тему (`AppsUseLightTheme` + `WM_SETTINGCHANGE`), `pipe_last_output`/`pipe_scrollback`, `hide_mouse_when_typing`, `blink_timeout_sec`, `--latency-log`, повний CLI (`--help`, `--version`, `init-config`, `settings`, `theme`, `--list-profiles`, `-W`, `--history`, `--shell`, `--opacity-cells`), `mux` (вкладки/спліти/zoom/перетягування), `ConfigEditor`, профілі, теми, сесії, скролбар, приглушення сплітів, broadcast input та Drag-and-Drop (`WM_DROPFILES`).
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
zig build linux      # бенчмарк PTY, статичні musl-тести та check-linux-vk
zig build openconsole # (Windows) завантажити свіжий OpenConsole у zig-out/bin
zig build -Dtarget=x86_64-windows   # крос-компіляція Windows (zterm.exe, zterm-client.exe)
```

Релізні архіви (`.github/workflows/release.yml`, автоматично для тегів `v*`):

```sh
./scripts/package-linux.sh                # dist/zterm-<ver>-linux-<arch>.tar.gz + .sha256 (з install.sh)
./scripts/package-windows.ps1             # dist/zterm-<ver>-windows-x86_64.zip + .sha256 (з OpenConsole + zterm.ps1)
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

Windows (Ryzen 7 9700X, RX 6800 XT, Windows 11, OpenConsole `1.25.2612.18001`, DSR-бар'єр `scripts/bench-win.ps1`): `plain` 6 МіБ — **23,0 мс (262,3 МіБ/с)** (vs inbox ConHost `246,3 мс`, **10,7×** швидше), `sgr` 3,1 МіБ — **27,5 мс (113,4 МіБ/с)**, `short` 1 МіБ — **41,0 мс (25,1 МіБ/с)** (vs ConHost `1044,9 мс`, **25,5×** швидше). Vulkan дає зіставну швидкість (`22,9 / 27,8 / 40,1 мс`). Windows soak-тести (`scripts/soak-win.ps1`): обидва рендери (OpenGL і Vulkan + `VK_LAYER_KHRONOS_validation`) — `exit=0`, `0` помилок валідації, `0` витоків `Handles`/`GDI`/`USER`.

## Будова

| Модуль | Призначення |
|---|---|
| `src/core` | VT-парсер, екран та історія, пошук, виділення, URL/hints, Kitty/Sixel/PNG, TOML, `CSI ?2027/?2048` |
| `src/render` | побудова кадру, інкрементальний кеш рядків, boxdraw + Powerline, кеш ZWJ-кластерів, скролбар, оверлеї |
| `src/input` | клавіші, прив'язки, mode-фільтри, Kitty keyboard protocol, миша |
| `src/config` | `zterm.toml` / `alacritty.toml`, валідатор, теми, профілі, реєстр `[modules]` (23 модулі) |
| `src/app` | стан застосунку, `mux` (вкладки/спліти), `palette_ui`, `config_editor`, `session`, QuickSelect, DnD URI |
| `src/vk` | спільний Vulkan 1.0 бекенд (`VK_KHR_win32_surface` + `VK_KHR_wayland_surface`) і SPIR-V шейдери |
| `src/linux` | Wayland, `wl_shm` + `EGL/GLES2` + Vulkan, FreeType/fontconfig/HarfBuzz `FontCache`, PTY, IPC, `zterm-client`, `portal_theme` |
| `src/win` | OpenGL 3.3 Core, DirectWrite (COLR/ZWJ/лігатури), OpenConsole / ConPTY, Named Pipe IPC, `zterm-client`, Taskbar/Notifications |
| `src/main.zig` | Win32 фронтенд (мультивіконний `--server`, вкладки/спліти, `ConfigEditor`, профілі, теми, сесії, DnD, broadcast) |
