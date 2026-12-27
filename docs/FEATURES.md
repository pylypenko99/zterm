# Можливості zterm (візуальний гід)

Детальний огляд ключових функцій **zterm** із живими GIF-демонстраціями, записаними напряму з `zterm.exe` (OpenGL 3.3 Core + OpenConsole `1.25.2612.18001` + `Cascadia Code`).

- Головна сторінка: [README.md](../README.md) · [README.uk.md](../README.uk.md)
- Встановлення: [INSTALL.md](INSTALL.md)
- Інтеграція з оболонкою: [SHELL-INTEGRATION.md](SHELL-INTEGRATION.md)
- Повний довідник параметрів: [CONFIG.md](CONFIG.md)
- Приклад конфігу: [zterm.example.toml](zterm.example.toml)

---

## Зміст

1. [Вкладки, спліти, zoom та Broadcast Input](#1-вкладки-спліти-zoom-та-broadcast-input)
2. [Графіка (Kitty Graphics + Sixel), BoxDraw, лігатури та ZWJ-емодзі](#2-графіка-kitty-graphics--sixel-boxdraw-лігатури-та-zwj-емодзі)
3. [Теми оформлення та авто-тема](#3-теми-оформлення-та-авто-тема)
4. [Графічний редактор конфігурації (`ConfigEditor`)](#4-графічний-редактор-конфігурації-configeditor)
5. [Пошук із Regex, QuickSelect, Command Palette та Vi-режим](#5-пошук-із-regex-quickselect-command-palette-та-vi-режим)
6. [Сервер/клієнт IPC, Shell Integration та прогрес `OSC 9;4`](#6-серверклієнт-ipc-shell-integration-та-прогрес-osc-94)
7. [Шпаргалка гарячих клавіш і модулів](#7-шпаргалка-гарячих-клавіш-і-модулів)

---

## 1. Вкладки, спліти, zoom та Broadcast Input

![Вкладки, спліти, приглушення неактивних панелей і broadcast input](media/mux-tabs-splits.gif)

Вбудований мультиплексор (`[modules.mux]`) працює однаково на **Linux** і **Windows**:

- **Вкладки**: створення, перейменування, закріплення (`pin`), переміщення вліво/вправо, перетягування мишею, автоматичне приховування панелі при одній вкладці (`show_tab_bar = "auto" | "always" | "never"`).
- **Спліти**: горизонтальні й вертикальні дерева панелей, перетягування розділювача мишею, зміна розміру з клавіатури, тимчасовий **zoom** активної панелі на все вікно.
- **Приглушення неактивних сплітів**: `unfocused_split_opacity` затемнює неактивні панелі, щоб фокус завжди був очевидним.
- **Broadcast Input**: `Ctrl+Alt+B` або `zterm msg broadcast on|off|toggle` дублює введення одночасно в усі панелі поточної вкладки.

| Дія | Гарячі клавіші | IPC (`zterm msg`) |
|---|---|---|
| Нова вкладка | `Ctrl+Shift+T` | `zterm msg new-tab` |
| Наступна / попередня вкладка | `Ctrl+Tab` / `Ctrl+Shift+Tab` | — |
| Перейменувати / закріпити вкладку | `Ctrl+Shift+A` / `Ctrl+Shift+I` | `rename-tab NAME` / `pin-tab` |
| Перемістити вкладку | `Alt+Shift+PageUp` / `PageDown` | `move-tab left\|right` |
| Горизонтальний / вертикальний спліт | `Ctrl+Shift+D` / `Ctrl+Shift+R` | `split horizontal\|vertical` |
| Перехід між панелями | `Alt+Shift+Стрілки` | — |
| Зміна розміру панелі | `Ctrl+Alt+Shift+Стрілки` | `resize-pane left\|right\|up\|down` |
| Zoom панелі | `Ctrl+Shift+M` | — |
| Broadcast Input | `Ctrl+Alt+B` | `broadcast on\|off\|toggle` |
| Закрити панель | `Ctrl+Shift+W` | `close-pane` |

```toml
[modules.mux]
enabled = true
show_tab_bar = "auto"
split_gap = 2
unfocused_split_opacity = 0.72
```

---

## 2. Графіка (Kitty Graphics + Sixel), BoxDraw, лігатури та ZWJ-емодзі

![Kitty RGBA, Kitty PNG, Sixel, BoxDraw, Powerline, лігатури та ZWJ-емодзі](media/graphics-emoji.gif)

`zterm` рендерить графіку й типографіку апаратно через **OpenGL** (за замовчуванням на обох ОС), **Vulkan 1.0** (`--renderer=vulkan`) або програмний `wl_shm` (Linux):

- **Kitty Graphics Protocol**: прямі буфери RGB/RGBA (`f=32`), PNG (`f=100`), файловий транспорт, кеш GPU-текстур, підтримка `z_index` (під текстом і над текстом).
- **Sixel (`DCS Pq`)**: апаратне виведення растрових зображень.
- **BoxDraw + Powerline**: власні піксельно-точні рамки (`U+2500..257F`), блочні символи (`U+2580..259F`) і Powerline-стрілки (`U+E0B0..E0BF`) без проміжків.
- **Лігатури**: HarfBuzz на Linux та DirectWrite `IDWriteTextAnalyzer` на Windows (`->`, `=>`, `!=`, `===`, `<=`, `>=`, `::`, `<->`).
- **Кольорові та ZWJ-емодзі**: `FT_LOAD_COLOR` на Linux та DirectWrite COLR (`rasterizeCluster`) на Windows із кешем кластерів у `src/render/`.
- **Тонка настройка шрифтів**: `font.antialias` (`lcd` / `grayscale` / `none`), `font.hinting`, `font.thickness`, `font.contrast` і `gamma_blending`.

```toml
[font]
normal = { family = "Cascadia Code" }
size = 11.5
ligatures = true
antialias = "grayscale"   # "lcd" | "grayscale" | "none"
hinting = "full"          # "none" | "slight" | "medium" | "full"
thickness = 0.0           # -1.0..2.0
contrast = 1.0            # 0.1..4.0

[modules.graphics]
enabled = true
kitty = true
sixel = true
max_memory_mb = 64
```

---

## 3. Теми оформлення та авто-тема

![Перемикання вбудованих тем оформлення у реальному часі](media/themes.gif)

У `zterm` вбудовано **10 готових тем** (`zterm-dark`, `zterm-light`, `foot`, `catppuccin-mocha`, `catppuccin-latte`, `gruvbox-dark`, `nord`, `tokyo-night`, `dracula`, `solarized-light`), а також підтримка користувацьких `.toml`-тем:

- **Інтерактивний вибір теми**: `Ctrl+Shift+K` із живим переглядом.
- **Швидке перемикання Dark/Light**: `Ctrl+Shift+L`.
- **Авто-тема (`mode = "auto"`)**: стежить за системною темою через `org.freedesktop.portal.Settings` (Linux) або реєстр `AppsUseLightTheme` + `WM_SETTINGCHANGE` (Windows, разом із темною/світлою рамкою DWM).
- **Підтримка `CSI ?2031`**: сповіщає TUI-програми (`nvim`, `fzf`, `delta`) про зміну теми.

```sh
zterm theme list
zterm theme install ./my-theme.toml --name=custom
zterm msg set-theme tokyo-night
zterm msg set-theme catppuccin-latte
zterm msg set-theme auto
```

---

## 4. Графічний редактор конфігурації (`ConfigEditor`)

![Графічний редактор конфігурації з живим переглядом](media/config-editor.gif)

Вбудований візуальний редактор налаштувань відкривається прямо всередині терміналу через `Ctrl+,`, `zterm settings` або `zterm msg config-editor open`:

- **Живий перегляд змін** (шрифт, відступи, тема, прозорість, скролбар, активні модулі) без редагування TOML вручну.
- **Валідація перед збереженням**: некоректні значення не зламають конфіг.
- **Керування з клавіатури та миші**: стрілки `Up/Down` (навігація), `Left/Right` або `Space`/`Enter` (зміна значення), `Esc` (відміна й повернення попередніх налаштувань).

```sh
zterm settings                        # відкрити одразу в редакторі
zterm msg config-editor open          # відкрити через IPC
zterm msg config-editor close         # закрити з відкатом незбережених змін
```

---

## 5. Пошук із Regex, QuickSelect, Command Palette та Vi-режим

![QuickSelect, пошук Regex, палітра команд і Vi-режим](media/search-quickselect-vi.gif)

Усе для роботи без миші:

- **QuickSelect (`Ctrl+Shift+U`)**: автоматично підсвічує URL, шляхи (`src/main.zig:42:10`), git SHA, IP-адреси, UUID і власні regex-правила (`[[modules.hints.rules]]`) однобуквеними мітками — натисніть мітку, щоб відкрити або скопіювати.
- **Пошук (`Ctrl+Shift+F` / `Ctrl+Shift+B`)**: інкрементальний пошук по всій історії з підтримкою **regex** і `smart_case`.
- **Command Palette (`Ctrl+Shift+P`)**: миттєвий нечіткий пошук по всіх діях терміналу.
- **Vi-режим (`Ctrl+Shift+Space`)**: навігація `h/j/k/l`, `w/b/e`, `gg/G`, візуальне виділення та копіювання з клавіатури.

| Функція | Гарячі клавіші | Модуль |
|---|---|---|
| QuickSelect | `Ctrl+Shift+U` | `[modules.hints]` |
| Показати/відкрити URL | `Ctrl+Shift+O` | `[modules.links]` |
| Пошук вперед / назад | `Ctrl+Shift+F` / `Ctrl+Shift+B` | `[modules.search]` |
| Command Palette | `Ctrl+Shift+P` | `[modules.command_palette]` |
| Vi-режим | `Ctrl+Shift+Space` | `[modules.vi_mode]` |

---

## 6. Сервер/клієнт IPC, Shell Integration та прогрес `OSC 9;4`

![Сервер/клієнт IPC, PowerShell OSC 133/7 та прогрес OSC 9;4](media/ipc-shell-progress.gif)

- **Демон і легкий клієнт (`--server`, `zterm-client`, `zterm msg`)**:
  - На **Linux**: Unix-сокети + статичний без-libc `zterm-client` (**1,49 мс** до старту оболонки) + спільний `FontCache`.
  - На **Windows**: Named Pipes (`\\.\pipe\zterm-...`) + легкий консольний `zterm-client.exe` + постійні іменовані сесії (`--attach`, `detach`, `sessions`, `kill-session`).
- **Shell Integration (`OSC 133` + `OSC 7`)**:
  - Готові скрипти у `extra/shell-integration/` для **`bash`**, **`zsh`**, **`fish`** і **`PowerShell`** (`zterm.ps1` для PS 5.1 і `pwsh` 7+).
  - Автоінжекція через `[modules.shell_integration] auto_inject = true` дає стрибки між командами (`Ctrl+Shift+Z` / `Ctrl+Shift+X`), копіювання/пейджер останнього виводу (`Ctrl+Shift+Y` / `Ctrl+Shift+G`), сповіщення про довгі команди та наслідування CWD у нових вкладках і сплітах.
- **Прогрес `OSC 9;4`**: відображається в Windows Taskbar (`ITaskbarList3`: `normal`, `error`, `indeterminate`, `paused`).

```sh
zterm --server                        # запустити фоновий сервер
zterm-client -d ~/Projects            # миттєво відкрити нове вікно
zterm-client --attach=work            # приєднатися або створити сесію
zterm msg ping                        # -> pong
zterm msg ls                          # список вікон, вкладок, панелей і рендера
zterm msg split horizontal            # керування активним вікном через IPC
zterm msg notify zterm "Build done!"  # системне сповіщення
```

---

## 7. Шпаргалка гарячих клавіш і модулів

| Категорія | Клавіші |
|---|---|
| Буфер обміну | `Ctrl+Shift+C` (копіювати), `Ctrl+Shift+V` / `Shift+Insert` (вставити) |
| Прокрутка | `Shift+PageUp` / `PageDown`, `Shift+Home` / `End` |
| Навігація по командах (OSC 133) | `Ctrl+Shift+Z` (попередній), `Ctrl+Shift+X` (наступний), `Ctrl+Shift+Y` (копіювати вивід) |
| Шрифт | `Ctrl+=` / `Ctrl+-` / `Ctrl+0` |
| Прозорість / повноекранний | `Ctrl+Shift+PageUp` / `PageDown`, `Alt+Enter` |
| Сесія (--server) | `Ctrl+Shift+Q` (detach іменованої сесії) |

Повний список із 23 незалежних модулів дивіться у [docs/CONFIG.md](CONFIG.md). Перемкнути будь-який модуль на Linux можна на льоту:

```sh
zterm msg modules
zterm msg module scrollbar on
zterm msg module ligatures toggle
```
