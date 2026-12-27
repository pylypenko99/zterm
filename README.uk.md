<p align="center">
  <img src="extra/zterm.svg" alt="zterm logo" width="88" />
</p>

<h1 align="center">zterm</h1>

<p align="center">
  Швидкий, модульний, GPU-прискорений термінал на Zig для <strong>Linux (Wayland)</strong> і <strong>Windows</strong>.
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>Українська</strong>
</p>

<p align="center">
  <a href="https://github.com/pylypenko99/zterm/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/pylypenko99/zterm/ci.yml?branch=main&style=flat-square&label=CI" alt="CI" /></a>
  <a href="https://github.com/pylypenko99/zterm/releases/latest"><img src="https://img.shields.io/github/v/release/pylypenko99/zterm?style=flat-square&color=89b4fa" alt="Release" /></a>
  <a href="https://ziglang.org/"><img src="https://img.shields.io/badge/Zig-0.17.1-f7a41d?style=flat-square&logo=zig&logoColor=white" alt="Zig 0.17.1" /></a>
  <img src="https://img.shields.io/badge/OS-Linux%20(Wayland)%20%7C%20Windows-a6e3a1?style=flat-square" alt="OS: Linux (Wayland) | Windows" />
  <a href="LICENSE"><img src="https://img.shields.io/github/license/pylypenko99/zterm?style=flat-square" alt="MIT License" /></a>
</p>

<p align="center">
  <img src="docs/media/hero.gif" alt="Демонстрація zterm: лігатури, ZWJ-емодзі, Kitty/Sixel графіка, спліти, теми та ConfigEditor" width="840" />
</p>

<p align="center">
  <a href="docs/INSTALL.md">Встановлення</a> ·
  <a href="docs/FEATURES.md">Візуальний гід</a> ·
  <a href="docs/CONFIG.md">Конфігурація</a> ·
  <a href="docs/SHELL-INTEGRATION.md">Shell Integration</a> ·
  <a href="CHANGELOG.md">Зміни</a> ·
  <a href="PLAN.md">План</a>
</p>

---

## Основні можливості

- **Швидкодія** — SIMD VT-парсер, L2-hot кільцевий буфер екрана, інкрементальний кеш рядків, таймер коалесингу кадрів, спільний `FontCache` у `--server` і статичний без-libc **`zterm-client`** (`1,49 мс` до старту оболонки).
- **23 незалежні модулі** — керування через `[modules.<name>]` у `zterm.toml`, пресети `full` / `minimal` та живе перемикання через `zterm msg module <name> on|off|toggle`.
- **Графіка та типографіка** — Kitty Graphics Protocol (RGB/RGBA/PNG/crop) і Sixel, піксельно-точні BoxDraw і Powerline, лігатури HarfBuzz / DirectWrite, кольорові й ZWJ-емодзі, а також налаштування згладжування, хінтингу, товщини, контрастності та гамма-змішування шрифтів.
- **Вбудований мультиплексор і навігація** — вкладки й спліти (`mux`), приглушення неактивних панелей, broadcast input (`Ctrl+Alt+B`), Command Palette (`Ctrl+Shift+P`), пошук із regex (`Ctrl+Shift+F`), Vi-режим (`Ctrl+Shift+Space`), клікабельні URL і QuickSelect (`Ctrl+Shift+U`), постійні іменовані сесії, захист від багаторядкової вставки та графічний **`ConfigEditor`** (`Ctrl+,`).
- **Нативний Wayland і паритет на Windows** — на Linux працюють `wl_shm`, **EGL/GLES2 (за замовчуванням)** та **Vulkan 1.0** (`--renderer=opengl|vulkan|shm|gpu|auto`), розмиття фону (`ext-background-effect-v1`), дробове масштабування, IME (`zwp_text_input_v3`), Drag-and-Drop, Primary Selection та авто-тема через портал. На Windows — **OpenGL 3.3 Core (за замовчуванням)**, спільний **Vulkan 1.0**, свіжий **OpenConsole**, Named Pipe IPC (`--server`/`--client`/`--attach`/`zterm msg`), IME біля курсора, COLR/ZWJ-емодзі, авто-тема (`AppsUseLightTheme`), сповіщення та прогрес у панелі завдань (`OSC 9;4`).
- **Сучасні VT-стандарти** — `OSC 7/8/9/52` (запис і читання)`/99/133/777`, `CSI ?2026` (sync), `CSI ?2027` (grapheme clustering), `CSI ?2031` (color-scheme reporting), `CSI ?2048` (in-band resize), протокол клавіатури Kitty, власний `terminfo` (`zterm` / `zterm-direct`) та готові скрипти інтеграції для `bash`, `zsh`, `fish` і `PowerShell`.

> `zterm` використовує власний конфіг (`~/.config/zterm/zterm.toml` на Linux, `%APPDATA%\zterm\zterm.toml` на Windows), який створюється під час першого запуску. Ключі у стилі `alacritty.toml` розпізнаються, але файли інших терміналів не читаються. Див. [docs/zterm.example.toml](docs/zterm.example.toml) і [docs/CONFIG.md](docs/CONFIG.md).

## Швидке встановлення

Докладна інструкція (контрольні суми, ярлик у меню «Пуск», `systemd`-сервіс, діагностика): [docs/INSTALL.md](docs/INSTALL.md).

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

> Тримайте `OpenConsole.exe` і `conpty.dll` поруч із `zterm.exe` — це в 10–25× швидше за вбудований ConHost.

**Linux x86_64 (Wayland)**

```sh
ver=0.1.3
curl -LO "https://github.com/pylypenko99/zterm/releases/download/v$ver/zterm-$ver-linux-x86_64.tar.gz"
tar xzf "zterm-$ver-linux-x86_64.tar.gz"
cd "zterm-$ver-linux-x86_64" && ./install.sh
```

**Arch Linux (AUR)**

```sh
paru -S zterm-git                                    # або: cd aur && makepkg -si
systemctl --user enable --now zterm-server.service   # опційний демон зі спільним FontCache
```

## Запуск і IPC

```sh
zterm                                    # запускає оболонку (ZTERM_SHELL -> конфіг -> $SHELL / pwsh)
zterm --shell=/usr/bin/fish              # вибір оболонки
zterm -d ~/Projects --profile=dev        # каталог і профіль
zterm --renderer=vulkan --theme=auto     # вибір рендера й системної теми
zterm --opacity=0.9 --blur               # прозорість і розмиття
zterm --server                           # фоновий демон зі спільним FontCache
zterm-client -d ~/Projects               # миттєве нове вікно (без libc на Linux)
zterm settings                           # графічний ConfigEditor (або Ctrl+,)
zterm --check-config                     # перевірка конфігу та імпортів
zterm msg modules                        # стан усіх 23 модулів
zterm msg module scrollbar on            # живе перемикання модуля
zterm msg broadcast toggle               # broadcast input у всі панелі вкладки
```

## Заміри та надійність

### Linux (headless `cage`, Intel Core i7-8550U, грудень 2026)

| Метрика | `zterm` | `foot 1.28.0 +pgo` |
|---|---:|---:|
| `ascii` (16 МіБ, DSR) | **80,39 МіБ/с** | 61,39 МіБ/с |
| `short` (16 МіБ, DSR) | **11,64 МіБ/с** (−35% CPU) | 11,42 МіБ/с |
| `sgr` (16 МіБ, DSR) | **116,10 МіБ/с** | 92,95 МіБ/с |
| `cyrillic` (16 МіБ, DSR) | **70,01 МіБ/с** | 37,63 МіБ/с |
| `cjk` (16 МіБ, DSR) | **48,04 МіБ/с** | 36,64 МіБ/с |
| `cursor` (16 МіБ, DSR) | **122,89 МіБ/с** | 116,85 МіБ/с |
| `scroll_region` (16 МіБ, DSR) | **46,22 МіБ/с** | 35,33 МіБ/с |
| Запуск (standalone → оболонка) | **3,03 мс** | 20,28 мс |
| Запуск (клієнт → оболонка) | **1,49 мс** | 1,66 мс |

### Windows 11 (Ryzen 7 9700X, RX 6800 XT, грудень 2026, DSR-бар'єр)

| Потік | `zterm` OpenGL + OpenConsole 1.25 | `zterm` Vulkan + OpenConsole 1.25 | `zterm` OpenGL + inbox ConHost |
|---|---:|---:|---:|
| `plain` (6 МіБ) | **23,0 мс (262,3 МіБ/с)** | **22,9 мс (263,2 МіБ/с)** | 246,3 мс (24,5 МіБ/с) |
| `sgr` (3,1 МіБ) | **27,5 мс (113,4 МіБ/с)** | **27,8 мс (112,4 МіБ/с)** | 188,8 мс (16,5 МіБ/с) |
| `short` (1 МіБ) | **41,0 мс (25,1 МіБ/с)** | **40,1 мс (25,8 МіБ/с)** | 1044,9 мс (1,0 МіБ/с) |

### Стрес-тести, валідація та візуальний паритет

- **2-годинний soak-тест на Linux** (`scripts/soak-test.sh`): `Verdict: PASS` (~2,16 млн рядків, `FDs 18 → 18`, `zombies = 0`, `RSS +1,63 МіБ`).
- **Windows `ReleaseSafe` chaos-стрес** (256 КіБ `os.urandom`, 69 КіБ ворожих VT/SGR/Kitty/Sixel, 1 МіБ рядок без `\n`, 5000 комбінуючих знаків, 256 КіБ OSC/DCS/APC + ST, швидкий resize + конкурентний IPC): `exit = 0` на OpenGL та Vulkan із `VK_LAYER_KHRONOS_validation` (**0 помилок валідації**).
- **Візуальний паритет `OpenGL` vs `Vulkan`** (800×528 еталонна сцена: TrueColor, 5 стилів підкреслення, лігатури, кирилиця/CJK, ZWJ-емодзі, boxdraw/Powerline, Kitty/Sixel, split dimming, Command Palette): **`0 / 416 000`** розбіжностей усередині вікна.

Відтворення локально:

```sh
./scripts/bench-vs-foot.sh --mb=16 --runs=3
./scripts/bench-startup.sh --runs=7
./scripts/bench-latency.sh
./scripts/bench-power.sh --runs=3
./scripts/bench-regression.sh
./scripts/soak-test.sh --duration=2h
```

## Збірка з вихідників

Потрібен **Zig 0.17.1**. На Linux потрібні dev-пакети `wayland`, `wayland-protocols`, `EGL`, `GLESv2`, `xkbcommon`, `freetype`, `fontconfig`, `harfbuzz` та `ncurses` (для `tic`).

```sh
zig build                          # збірка zterm, zterm-client, zterm-bench
zig build test                     # unit-, compliance- та fuzz-тести
zig build linux                    # бенчмарк PTY, статичні musl-тести та перевірка Vulkan
zig build openconsole              # (Windows) завантажити свіжий OpenConsole у zig-out/bin
zig build -Dtarget=x86_64-windows  # крос-компіляція під Windows
```

Релізні архіви збираються автоматично в `.github/workflows/release.yml` для тегів `v*`, або локально:

```sh
./scripts/package-linux.sh         # dist/zterm-<ver>-linux-<arch>.tar.gz + .sha256
./scripts/package-windows.ps1      # dist/zterm-<ver>-windows-x86_64.zip + .sha256
```

## Архітектура

| Модуль | Призначення |
|---|---|
| `src/core` | VT-парсер, екран та історія, пошук, виділення, URL/hints, Kitty/Sixel/PNG, TOML, `CSI ?2027/?2048` |
| `src/render` | Побудова кадру, інкрементальний кеш рядків, boxdraw + Powerline, кеш ZWJ-кластерів, скролбар, оверлеї |
| `src/input` | Клавіші, прив'язки, mode-фільтри, Kitty keyboard protocol, миша |
| `src/config` | Парсер `zterm.toml` / `alacritty.toml`, валідатор, теми, профілі, реєстр `[modules]` |
| `src/app` | Стан застосунку, `mux` (вкладки/спліти), `palette_ui`, `config_editor`, `session`, QuickSelect, DnD URI |
| `src/vk` | Спільний Vulkan 1.0 бекенд (`VK_KHR_win32_surface` + `VK_KHR_wayland_surface`) і SPIR-V шейдери |
| `src/linux` | Wayland, `wl_shm` + EGL/GLES2 + Vulkan, FreeType/fontconfig/HarfBuzz `FontCache`, PTY, IPC, `zterm-client`, `portal_theme` |
| `src/win` | OpenGL 3.3 Core, DirectWrite (COLR/ZWJ/лігатури), OpenConsole/ConPTY, Named Pipe IPC, `zterm-client`, сповіщення/прогрес |
| `src/main.zig` | Win32 фронтенд (мультивіконний `--server`, вкладки/спліти, `ConfigEditor`, профілі, теми, сесії, DnD, broadcast) |

## Внесок і ліцензія

Баг-репорти, ідеї та pull request'и вітаються — див. [CONTRIBUTING.md](CONTRIBUTING.md) і [CHANGELOG.md](CHANGELOG.md).

Ліцензія: [MIT](LICENSE).
