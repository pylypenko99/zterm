# Встановлення zterm

Готові збірки публікуються на сторінці [Releases](https://github.com/pylypenko99/zterm/releases/latest) для кожного тегу `v*`.

| Файл | Платформа | Вміст |
|---|---|---|
| `zterm-<версія>-windows-x86_64.zip` | Windows 10/11 x64 | `zterm.exe`, `zterm-client.exe`, свіжий `OpenConsole.exe` + `conpty.dll`, `shell-integration\`, документація |
| `zterm-<версія>-linux-x86_64.tar.gz` | Linux x86_64 (Wayland) | `bin/`, `share/` (desktop-файл, іконка, man, completions, terminfo, shell-integration), `install.sh` |
| `*.sha256`, `SHA256SUMS.txt` | — | контрольні суми SHA-256 |

---

## Швидке встановлення в одну команду

**Windows 10/11 (PowerShell):**

```powershell
irm https://raw.githubusercontent.com/pylypenko99/zterm/main/scripts/install.ps1 | iex
```

**Linux x86_64 (Wayland):**

```sh
curl -fsSL https://raw.githubusercontent.com/pylypenko99/zterm/main/scripts/install.sh | sh
```

**Arch Linux (AUR):**

```sh
paru -S zterm-git
```

Опційні змінні середовища:

| Змінна | Платформа | Призначення |
|---|---|---|
| `ZTERM_VERSION` | Windows / Linux | встановити конкретну версію (наприклад, `0.1.3`) замість останньої |
| `ZTERM_INSTALL_DIR` | Windows | інша тека (за замовчуванням `%LOCALAPPDATA%\Programs\zterm`) |
| `ZTERM_NO_PATH=1` | Windows | не змінювати `PATH` користувача |
| `ZTERM_NO_SHORTCUT=1` | Windows | не створювати ярлик у меню «Пуск» |
| `PREFIX` | Linux | інший префікс (за замовчуванням `~/.local`, для системного — `/usr/local`) |

Нижче — детальне **ручне встановлення**, якщо ви хочете виконати кожен крок окремо.

---

## Зміст

1. [Windows](#1-windows)
2. [Linux: архів](#2-linux-архів)
3. [Arch Linux (AUR)](#3-arch-linux-aur)
4. [Збірка з вихідників](#4-збірка-з-вихідників)
5. [Перший запуск і конфіг](#5-перший-запуск-і-конфіг)
6. [Оновлення та видалення](#6-оновлення-та-видалення)
7. [Розв'язання проблем](#7-розвязання-проблем)

---

## 1. Windows

**Вимоги:** Windows 10 або 11 (x64), відеодрайвер з OpenGL 3.3 (будь-яка сучасна відеокарта) — або Vulkan 1.0 для `--renderer=vulkan`.

### 1.1. Встановлення (PowerShell)

```powershell
$ver  = '0.1.3'
$dest = "$env:LOCALAPPDATA\Programs\zterm"
$zip  = "$env:TEMP\zterm-$ver.zip"

Invoke-WebRequest "https://github.com/pylypenko99/zterm/releases/download/v$ver/zterm-$ver-windows-x86_64.zip" -OutFile $zip

# Перевірити контрольну суму (порівняйте з SHA256SUMS.txt на сторінці релізу)
(Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()

Expand-Archive $zip -DestinationPath $env:TEMP -Force
New-Item -ItemType Directory -Force $dest | Out-Null
Copy-Item "$env:TEMP\zterm-$ver-windows-x86_64\*" $dest -Recurse -Force

# Додати в PATH користувача (щоб працювали `zterm` і `zterm-client` з будь-якої консолі)
$p = [Environment]::GetEnvironmentVariable('Path', 'User')
if ($p -notlike "*$dest*") { [Environment]::SetEnvironmentVariable('Path', "$p;$dest", 'User') }
```

Після цього відкрийте нову консоль і запустіть `zterm`.

### 1.2. Ярлик у меню «Пуск»

```powershell
$dest = "$env:LOCALAPPDATA\Programs\zterm"
$lnk  = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\zterm.lnk"
$sh   = New-Object -ComObject WScript.Shell
$s    = $sh.CreateShortcut($lnk)
$s.TargetPath = "$dest\zterm.exe"
$s.WorkingDirectory = $env:USERPROFILE
$s.Save()
```

### 1.3. Що лежить в архіві

```text
zterm-0.1.3-windows-x86_64\
├── zterm.exe            # термінал (GUI)
├── zterm-client.exe     # легкий консольний клієнт: zterm-client msg …, нові вікна через --server
├── OpenConsole.exe      # свіжий OpenConsole — у 10–25× швидший за вбудований ConHost
├── conpty.dll
├── shell-integration\   # zterm.ps1 (+ bash/zsh/fish для WSL/SSH)
├── docs\                # ця документація
├── zterm.example.toml   # повний шаблон конфігу з коментарями
├── README.md
└── LICENSE
```

> [!IMPORTANT]
> Тримайте `OpenConsole.exe` і `conpty.dll` **поруч** із `zterm.exe`. Без них `zterm` переходить на вбудований у Windows ConHost, який значно повільніший.

### 1.4. Оболонка за замовчуванням

`ZTERM_SHELL` → `[terminal.shell]` у конфігу → `pwsh.exe` (PowerShell 7, якщо встановлено) → `powershell.exe`.

```toml
# %APPDATA%\zterm\zterm.toml
[terminal.shell]
program = "pwsh.exe"
args = ["-NoLogo"]
```

```powershell
zterm --shell=cmd.exe            # разово
zterm -- wsl.exe -d Ubuntu       # запустити команду замість оболонки
```

Далі: [увімкніть shell integration](SHELL-INTEGRATION.md#3-windows-powershell).

---

## 2. Linux: архів

**Вимоги:** Wayland-композитор (GNOME, KDE Plasma, Sway, Hyprland, river, …) і бібліотеки:

```sh
# Debian / Ubuntu
sudo apt install libwayland-client0 libwayland-cursor0 libwayland-egl1 libegl1 libgles2 \
                 libxkbcommon0 libfreetype6 libfontconfig1 libharfbuzz0b
# Fedora
sudo dnf install wayland libxkbcommon freetype fontconfig harfbuzz mesa-libEGL mesa-libGLES
# Опційно: Vulkan (--renderer=vulkan), кольорові емодзі, сповіщення
sudo apt install libvulkan1 fonts-noto-color-emoji libnotify-bin
```

### 2.1. Встановлення

```sh
ver=0.1.3
curl -LO "https://github.com/pylypenko99/zterm/releases/download/v$ver/zterm-$ver-linux-x86_64.tar.gz"
curl -LO "https://github.com/pylypenko99/zterm/releases/download/v$ver/zterm-$ver-linux-x86_64.tar.gz.sha256"
sha256sum -c "zterm-$ver-linux-x86_64.tar.gz.sha256"

tar xzf "zterm-$ver-linux-x86_64.tar.gz"
cd "zterm-$ver-linux-x86_64"
./install.sh                       # у ~/.local (без sudo)
# або системно:
sudo PREFIX=/usr/local ./install.sh
```

`install.sh` копіює `bin/` і `share/` у `$PREFIX`, оновлює шлях у `zterm.desktop`, компілює `terminfo` (`tic`) і оновлює базу desktop-файлів. Переконайтеся, що `~/.local/bin` є у `PATH`:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
```

### 2.2. Що встановлюється

| Шлях (`PREFIX=~/.local`) | Призначення |
|---|---|
| `bin/zterm`, `bin/zterm-client` | термінал і миттєвий клієнт (`1,49 мс` до старту оболонки) |
| `share/applications/zterm.desktop` | пункт у меню застосунків |
| `share/icons/hicolor/scalable/apps/zterm.svg` | іконка |
| `share/zterm/shell-integration/` | скрипти bash/zsh/fish/PowerShell |
| `share/zterm/terminfo/zterm.terminfo` | `TERM=zterm` / `zterm-direct` |
| `share/man/man1/zterm.1`, `share/man/man5/zterm.toml.5` | `man zterm`, `man zterm.toml` |
| `share/{bash-completion,fish,zsh}/…` | автодоповнення |
| `share/systemd/user/zterm-server.service` | фоновий сервер зі спільним кешем шрифтів |
| `share/doc/zterm/` | документація та `zterm.example.toml` |

### 2.3. Фоновий сервер (опційно)

`zterm --server` тримає завантажені шрифти й відкриває нові вікна майже миттєво через `zterm-client`:

```sh
systemctl --user enable --now zterm-server.service
zterm-client                       # нове вікно
zterm-client -d ~/Projects         # у заданій теці
```

Прив'язка в Sway/Hyprland:

```text
bindsym $mod+Return exec zterm-client          # sway
bind = SUPER, Return, exec, zterm-client       # hyprland
```

---

## 3. Arch Linux (AUR)

```sh
paru -S zterm-git            # або yay -S zterm-git
# локально з репозиторію:
git clone https://github.com/pylypenko99/zterm && cd zterm/aur && makepkg -si
```

Пакет встановлює все те саме в `/usr`, плюс системний конфіг `/etc/xdg/zterm/zterm.toml`.

---

## 4. Збірка з вихідників

Потрібен **Zig 0.17.1**.

```sh
git clone https://github.com/pylypenko99/zterm && cd zterm
zig build -Doptimize=ReleaseFast     # zig-out/bin/zterm, zterm-client
zig build test                       # тести
```

- **Linux** — додатково потрібні dev-пакети: `wayland`, `wayland-protocols`, `wayland-scanner`, `libxkbcommon`, `freetype`, `fontconfig`, `harfbuzz`, `EGL`/`GLESv2`, `ncurses` (для `tic`).
- **Windows** — нічого, крім Zig. Свіжий OpenConsole: `zig build openconsole` (кладе `OpenConsole.exe` + `conpty.dll` у `zig-out\bin`).
- **Крос-компіляція** Windows з Linux: `zig build -Dtarget=x86_64-windows`.

Релізні архіви локально:

```sh
./scripts/package-linux.sh --version=0.1.3          # dist/zterm-0.1.3-linux-x86_64.tar.gz
```

```powershell
.\scripts\package-windows.ps1 -Version 0.1.3        # dist\zterm-0.1.3-windows-x86_64.zip
```

---

## 5. Перший запуск і конфіг

`zterm` має **власний** конфіг і не читає конфіги інших терміналів. Під час першого запуску він сам створює повний документований файл:

| ОС | Шлях |
|---|---|
| Windows | `%APPDATA%\zterm\zterm.toml` |
| Linux | `~/.config/zterm/zterm.toml` (або `$XDG_CONFIG_HOME/zterm/zterm.toml`) |

```sh
zterm --check-config          # перевірити синтаксис, ключі та діапазони значень
zterm init-config --force     # перезаписати конфіг свіжим шаблоном
zterm settings                # графічний редактор конфігу (або Ctrl+, у вікні)
zterm --config=./my.toml      # разово використати інший файл
```

Зміни у файлі застосовуються **на льоту** (`general.live_config_reload = true`). Рекомендовані перші кроки:

```toml
[font]
normal = { family = "Cascadia Code" }   # Linux: "JetBrains Mono", "Fira Code" …
size = 12.0

[window]
padding = { x = 8, y = 6 }
opacity = 0.95

[modules.shell_integration]
auto_inject = true                     # див. docs/SHELL-INTEGRATION.md

[modules.theme]
mode = "auto"                          # слідувати темі системи
```

Повний довідник: [CONFIG.md](CONFIG.md).

---

## 6. Оновлення та видалення

**Windows** — розпакуйте новий архів поверх старої теки (конфіг у `%APPDATA%\zterm` не зачіпається). Видалення:

```powershell
Remove-Item -Recurse "$env:LOCALAPPDATA\Programs\zterm"
Remove-Item -Recurse "$env:APPDATA\zterm"        # конфіг, теми, сесії (за бажанням)
```

**Linux (архів)** — запустіть `install.sh` нової версії. Видалення (для `PREFIX=~/.local`):

```sh
rm -f ~/.local/bin/zterm ~/.local/bin/zterm-client ~/.local/share/applications/zterm.desktop
rm -rf ~/.local/share/zterm ~/.local/share/doc/zterm
rm -rf ~/.config/zterm                            # конфіг (за бажанням)
```

**AUR** — `paru -Syu` / `sudo pacman -R zterm-git`.

---

## 7. Розв'язання проблем

| Симптом | Рішення |
|---|---|
| Windows: SmartScreen «Windows захистив ваш ПК» | Збірки не підписані. Натисніть **Докладніше → Усе одно запустити** або `Unblock-File $dest\*.exe`. |
| Windows: вивід повільний | Перевірте, що `OpenConsole.exe` і `conpty.dll` лежать поруч із `zterm.exe`. |
| Чорне вікно / помилка OpenGL | Оновіть відеодрайвер або спробуйте `zterm --renderer=vulkan` (Linux: також `--renderer=shm`). |
| Linux: `error while loading shared libraries` | Встановіть бібліотеки з [розділу 2](#2-linux-архів). |
| Linux: вікно не відкривається з X11 | `zterm` працює лише у Wayland-сесії (`echo $WAYLAND_DISPLAY` не має бути порожнім). |
| SSH: `unknown terminal type zterm` (якщо ви задали `[terminal] term = "zterm"`) | Скопіюйте terminfo на сервер: `infocmp -x zterm \| ssh host -- tic -x -` або поверніть значення за замовчуванням `term = "xterm-256color"`. |
| Конфіг ігнорується | `zterm --check-config` покаже помилки з номерами рядків. |

---

Див. також: [README](../README.uk.md) · [SHELL-INTEGRATION.md](SHELL-INTEGRATION.md) · [CONFIG.md](CONFIG.md) · [FEATURES.md](FEATURES.md) · [CHANGELOG.md](../CHANGELOG.md)
