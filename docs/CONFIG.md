# Довідник конфігурації `zterm`

`zterm` використовує власний конфіг `zterm.toml` у форматі TOML (ключі в стилі `alacritty.toml` розпізнаються, але файли інших терміналів не читаються), додаючи власні секції модульної архітектури `[modules]`, прозорість/розмиття, вкладки/спліти, теми, графіку та вибір оболонки.

Готовий повний шаблон із усіма 12 категоріями параметрів, значеннями за замовчуванням і коментарями лежить у [zterm.example.toml](zterm.example.toml). Згенерувати його у свій профіль можна вбудованою командою:

```sh
zterm init-config                  # створює ~/.config/zterm/zterm.toml
zterm init-config --force          # перезаписує наявний файл
zterm init-config --config=PATH    # записує у довільний шлях
```

---

## 1. Де шукається конфіг і як працює перезавантаження

Порядок пошуку файлу конфігурації (`zterm` читає лише власний конфіг):

1. Прапор командного рядка `--config=/шлях/до/файлу.toml`
2. На Linux:
   - `$XDG_CONFIG_HOME/zterm/zterm.toml` (або `~/.config/zterm/zterm.toml`, якщо існує)
   - `/etc/xdg/zterm/zterm.toml` (системний конфіг за замовчуванням із пакета Arch/AUR)
3. На Windows:
   - `%APPDATA%\zterm\zterm.toml`

Якщо жодного файлу немає, під час першого запуску `zterm` сам створює `~/.config/zterm/zterm.toml` (на Windows — `%APPDATA%\zterm\zterm.toml`) із повного шаблону [zterm.example.toml](zterm.example.toml).

Підтримується імпорт інших файлів через `general.import` (або застарілий `import`):

```toml
[general]
import = ["~/.config/zterm/colors.toml", "keys.toml"]
live_config_reload = true
working_directory = "None"
save_session = false   # авто-збереження/відновлення вкладок, сплітів і робочих тек; вікно з командою (`zterm -e ...`) сесію не чіпає
session_file = ""      # порожній рядок -> $XDG_STATE_HOME/zterm/session.txt
```

- Глибина вкладеності імпортів — до 5 рівнів.
- Відсутні імпортовані файли пропускаються під час запуску (як у Alacritty), але синтаксичні помилки в наявних імпортах зупиняють перезавантаження та зберігають останню робочу конфігурацію.
- Значення в головному файлі перевизначають імпортовані.
- При `general.live_config_reload = true` конфіг і всі його імпорти (включно з атомарною заміною файлу редактором та символічними посиланнями) перезавантажуються автоматично як на Linux (`inotify`), так і на Windows; усі зміни модулів застосовуються в усіх відкритих вікнах і панелях.
- Також доступні ручне перезавантаження (`zterm msg reload-config` / дія `ReloadConfig`) і перевірка конфігу без відкриття вікна (`zterm --check-config [--config=PATH]`).

---

## 2. Вибір оболонки за замовчуванням

`zterm` обирає оболонку в такому порядку пріоритету:

1. Явна команда після `--` або `-e` (наприклад: `zterm -- htop` або `zterm -e fish -c "ls"`).
2. Прапор `--shell=/шлях/до/оболонки` (наприклад: `zterm --shell=/usr/bin/zsh`).
3. Секція `[terminal.shell]` (або `[shell]`) у конфіг-файлі.
4. Змінна середовища `ZTERM_SHELL`.
5. Системна оболонка:
   - **Linux**: `$SHELL`, а якщо не задана — `/bin/sh`.
   - **Windows**: `pwsh.exe` (якщо знайдена в `PATH`), інакше `powershell.exe`.

У режимі `--client` (якщо `terminal.shell` не зафіксовано в конфігу сервера), клієнт передає свій `ZTERM_SHELL` / `SHELL` на сервер, тож кожне нове вікно відкриває оболонку клієнта.

### Приклади

```toml
# Простий рядок
[terminal]
shell = "/usr/bin/fish"

# Або таблиця з аргументами (наприклад, login shell)
[terminal.shell]
program = "/usr/bin/zsh"
args = ["-l"]

# Windows PowerShell 7
# [terminal.shell]
# program = "pwsh.exe"
# args = ["-NoLogo"]
```

---

## 3. Прозорість і розмиття фону

`zterm` підтримує прозорість на обох платформах і на обох Linux-бекендах (`wl_shm` та `EGL/GLES2`).

```toml
[window]
opacity = 0.88          # 0.0 (повністю прозорий) .. 1.0 (непрозорий)
opacity_cells = false   # true — також робити напівпрозорими кольорові фони клітинок (nvim/tmux)
blur = true             # Wayland ext-background-effect-v1 / Windows 11 Acrylic

[modules.appearance]
enabled = true
opacity = 0.88
opacity_cells = false
blur = true
```

### Як це працює

- **Linux (`wl_shm`)**: при `opacity < 1.0` автоматично перемикається на `WL_SHM_FORMAT_ARGB8888` із premultiplied alpha та очищає `opaque_region`. Текст, курсор, виділення та оверлеї лишаються чіткими й контрастними.
- **Linux (`EGL/GLES2`)**: передає `opacity` напряму у `glClearColor` та alpha-блендинг фонових квадів.
- **Linux (`blur`)**: використовує протокол `ext-background-effect-v1` (якщо композитор оголошує підтримку blur). Для композиторів без цього протоколу (наприклад, окремі конфігурації `river` / `hyprland` / `sway`) розмиття вмикається правилом композитора для `app_id = "zterm"`.
- **Windows**: при `blur = true` застосовує Windows 11 `DWMWA_SYSTEMBACKDROP_TYPE` (`Acrylic` при `blur = true`, `Mica` при `opacity < 1.0` без `blur`) і `SetLayeredWindowAttributes` для живого регулювання прозорості.

### Керування на льоту

- `Ctrl+Shift+PageUp` — збільшити непрозорість (`+0.05`).
- `Ctrl+Shift+PageDown` — зменшити непрозорість (`-0.05`).
- Дія `ResetOpacity` (доступна через Command Palette `Ctrl+Shift+P`) — повернути значення з конфігу.
- CLI: `zterm --opacity=0.85 --opacity-cells --blur`.
- IPC: `zterm msg set-opacity 0.80` або `zterm msg module appearance off`.

---

## 4. Основні секції TOML

### `[window]`

| Параметр | Тип | За замовчуванням | Опис |
|---|---|---|---|
| `dimensions.columns` | int | `80` | Початкова ширина у стовпцях (`>= 2`) |
| `dimensions.lines` | int | `24` | Початкова висота у рядках (`>= 1`) |
| `padding.x` | int | `0` | Горизонтальний відступ у px |
| `padding.y` | int | `0` | Вертикальний відступ у px |
| `dynamic_padding` | bool | `false` | Рівномірно розподіляти залишкові пікселі навколо сітки (Linux Wayland + Windows) |
| `opacity` | float | `1.0` | Непрозорість фону (`0.0..1.0`) |
| `opacity_cells` | bool | `false` | Застосовувати `opacity` до кольорових фонів клітинок |
| `blur` | bool | `false` | Увімкнути розмиття фону |
| `renderer` | string | `"opengl"` | Бекенд: `"opengl"` (за замовчуванням), `"vulkan"` (Linux Wayland + Windows), `"shm"` (Linux), `"gpu"`, `"auto"` |
| `gamma_blending` | bool | `false` | Гамма-коректне змішування шрифтів (linear light) |
| `title` | string | `"zterm"` | Початковий заголовок вікна |
| `dynamic_title` | bool | `true` | Дозволити програмам змінювати заголовок через OSC 0/2 |
| `startup_mode` | string | `"Windowed"` | `"Windowed"`, `"Maximized"`, `"Fullscreen"` |
| `decorations` | string | `"Full"` | `"Full"` (системна рамка) або `"None"` (без рамки) |
| `class.instance` / `class.general` | string | `"zterm"` | Wayland `app_id` / клас вікна |

### `[font]`

| Параметр | Тип | За замовчуванням | Опис |
|---|---|---|---|
| `normal.family` | string | `"monospace"` / `"Consolas"` | Сімейство шрифту |
| `bold.family` | string | — | Окреме сімейство шрифту для жирного накреслення |
| `italic.family` | string | — | Окреме сімейство шрифту для курсиву |
| `bold_italic.family` | string | — | Окреме сімейство шрифту для жирного курсиву |
| `offset.x` / `offset.y` | int | `0` / `0` | Зміщення розміру комірки шрифту в px (`-64..64`) |
| `antialias` | string | `"grayscale"` | Згладжування гліфів (Linux FreeType та Windows DirectWrite): `"lcd"` — субпіксельне, можлива кольорова облямівка; `"grayscale"` — нейтральні контури, як у foot; `"none"` — без згладжування. Невідоме значення дає попередження і `"grayscale"`. Не залежить від `gamma_blending` |
| `hinting` | string | `"full"` | Рівень хінтингу (Linux FreeType та Windows DirectWrite): `"none"`, `"slight"`, `"medium"`, `"full"`. Невідоме значення дає попередження і `"full"` |
| `thickness` | float | `0.0` | Корекція товщини штрихів контурів (`-1.0..2.0`, Linux FreeType та Windows DirectWrite) |
| `contrast` | float | `1.0` | Контрастність покриття гліфів (`0.1..4.0`, степенева крива `1 / contrast`; працює разом із `antialias` та `gamma_blending`, не чіпає кольорові емодзі) |
| `size` | float | `11.25` | Розмір у пунктах (`1..200`) |
| `ligatures` | bool | `true` | Лігатури HarfBuzz (із fast-path для звичайного тексту) |
| `builtin_box_drawing` | bool | `true` | Вбудований рендер рамок, блоків і Powerline |
| `glyph_offset.x` / `glyph_offset.y` | int | `0` / `0` | Зміщення гліфа всередині клітинки в px (`-64..64`) |

### `[scrolling]`

| Параметр | Тип | За замовчуванням | Опис |
|---|---|---|---|
| `history` | int | `10000` | Максимум рядків історії (`0..1000000`) |
| `multiplier` | int | `3` | Рядків на один крок колеса миші |

### `[cursor]`

| Параметр | Тип | За замовчуванням | Опис |
|---|---|---|---|
| `style.shape` | string | `"Block"` | `"Block"`, `"Beam"`, `"Underline"` |
| `style.blinking` | string | `"Off"` | `"Off"`, `"On"`, `"Always"` |
| `blink_interval` | int | `750` | Інтервал блимання в мс (`10..60000`) |
| `blink_timeout` | int | `5` | Зупинка миготіння після бездіяльності, сек (`0` — вимкнено) |
| `thickness` | float | `0.15` | Товщина курсора `Beam`/`Underline` (`0.01..1.0`) |
| `vi_mode_style` | string/table | `"None"` | Форма курсора у Vi-режимі (`"None"`, `"Block"`, `"Beam"`, `"Underline"`) |
| `unfocused_hollow` | bool | `true` | Порожній курсор, коли вікно неактивне |

### `[selection]`

| Параметр | Тип | За замовчуванням | Опис |
|---|---|---|---|
| `save_to_clipboard` | bool | `false` | Автокопіювання виділеного тексту в clipboard |
| `semantic_escape_chars` | string | типові роздільники | Символи-межі для подвійного кліку (виділення слова) |

### `[colors]` та `[colors.light]`

```toml
[colors]
theme = "dark"            # "dark" | "light" | "auto" (портал робочого столу)
scheme = "zterm-dark"     # вбудована або користувацька тема (~/.config/zterm/themes/<name>.toml)
light_scheme = "zterm-light"
draw_bold_text_with_bright_colors = false

[colors.primary]
foreground = "#d8d8d8"
background = "#181818"

[colors.cursor]
cursor = "#f4bf75"
# text = "#181818"

[colors.vi_mode_cursor]
# cursor = "#00ffaa"
# text = "#181818"

# Необов'язкова палітра для SGR dim (індекси 0..7):
# [colors.dim]
# red = "#722c2c"

[colors.selection]
# Якщо обидва параметри не задані — кольори клітинки інвертуються.
# Підтримується псевдонім Alacritty `text` замість `foreground`.
foreground = "#ffffff"
background = "#008000"

[colors.search.matches]
foreground = "#ffffff"
background = "#665500"

[colors.search.focused_match]
foreground = "#000000"
background = "#ffa500"

[colors.tabs]
background = "#202020"
# active_background / active_foreground — за замовчуванням беруться з colors.primary
inactive_foreground = "#9a9a9a"
accent = "#6a9fb5"
separator = "#3a3a3a"

[colors.pane]
active_border = "#6a9fb5"
inactive_border = "#3a3a3a"

[colors.palette]
background = "#1f2229"
border = "#6a9fb5"
title = "#f4bf75"
prompt_background = "#14171d"
foreground = "#d8d8d8"
selected_background = "#364964"
selected_foreground = "#ffffff"
dim_foreground = "#9aa5b1"

[colors.normal]
black = "#181818"
red = "#ac4242"
green = "#90a959"
yellow = "#f4bf75"
blue = "#6a9fb5"
magenta = "#aa759f"
cyan = "#75b5aa"
white = "#d8d8d8"

[colors.bright]
black = "#6b6b6b"
red = "#c55555"
green = "#aac474"
yellow = "#feca88"
blue = "#82b8c8"
magenta = "#c28cb8"
cyan = "#93d3c3"
white = "#f8f8f8"

# Опційна світла тема (використовується при Ctrl+Shift+L або theme = "light")
[colors.light.primary]
foreground = "#1e1e2e"
background = "#f7f7f7"
```

Також підтримуються `[[colors.indexed_colors]]` (`index`, `color`) та формати кольорів `#rrggbb`, `#rgb`, `0xrrggbb`, `rgb:rr/gg/bb`.

Вбудовані теми: `zterm-dark`, `zterm-light`, `foot`, `catppuccin-mocha`, `catppuccin-latte`, `gruvbox-dark`, `nord`, `tokyo-night`, `dracula`, `solarized-light`.

Користувацькі теми зберігаються у `~/.config/zterm/themes/*.toml` (або `%APPDATA%\zterm\themes\*.toml` на Windows) і керуються командою `zterm theme list|install <FILE> [--name=NAME]|remove <NAME>`.

### `[profiles.<name>]`

Іменовані профілі дозволяють швидко відкривати нові вкладки чи вікна з власними оболонкою, каталогом, заголовком, темою, шрифтом, прозорістю та змінними середовища:

```toml
[profiles.dev]
working_directory = "~/Projects"
title = "Dev"
theme = "tokyo-night"
[profiles.dev.font]
size = 12.0
[profiles.dev.env]
EDITOR = "nvim"

[profiles.ssh]
title = "SSH"
theme = "nord"
shell = { program = "ssh", args = ["user@host"] }

[profiles.admin]
title = "Admin"
theme = "gruvbox-dark"
shell = { program = "sudo", args = ["-i"] }
```

Запуск: `zterm --profile=dev`, `zterm --client --profile=ssh`, `zterm --list-profiles`, `Ctrl+Shift+N` (вибір профілю у вікні; `Shift+Enter` відкриває нове вікно) або `zterm msg new-tab --profile=admin` / `zterm msg new-window --profile=dev`.

### `[bell]`, `[terminal]`, `[paste]`, `[notifications]`, `[env]`

| Параметр | Тип | За замовчуванням | Опис |
|---|---|---|---|
| `bell.duration` | int | `0` | Тривалість візуального спалаху при BEL, мс (`0..5000`; `0` — вимкнено) |
| `bell.color` | string | `"#ffffff"` | Колір візуального спалаху (`#rrggbb` / `0xrrggbb` / `rgb:r/g/b`) |
| `bell.command` | string / table | — | Зовнішня команда при BEL (рядок або `{ program, args }`) |
| `terminal.shell` | string / table | `$SHELL` | Оболонка за замовчуванням |
| `terminal.term` | string | `"xterm-256color"` | Значення `TERM` (доступні вбудовані terminfo `"zterm"` і `"zterm-direct"`) |
| `terminal.osc52` | string | `"OnlyCopy"` | Політика OSC 52: `"Disabled"`, `"OnlyCopy"`, `"OnlyPaste"`, `"CopyPaste"` |
| `terminal.confirm_multiline_paste` | bool | `true` | Підтвердження багаторядкової вставки без `bracketed paste` |
| `mouse.hide_when_typing` | bool | `false` | Ховати курсор миші під час набору тексту |
| `paste.confirm_multiline` | bool | `true` | Псевдонім для `terminal.confirm_multiline_paste` |
| `notifications.threshold_sec` | int | `10` | Поріг тривалості команди OSC 133 для авто-сповіщення (с) |
| `bell.notify_threshold_sec` | int | `10` | Псевдонім для `notifications.threshold_sec` |
| `env.<KEY>` | string | — | Додаткові змінні середовища для дочірніх процесів |

---

## 5. Модульна архітектура (`[modules]`)

Кожна функція — окремий модуль у `src/config/modules.zig`. Будь-який модуль можна вимкнути (з нульовими накладними витратами), налаштувати параметри або стартувати з пресета `preset = "minimal"` і ввімкнути лише потрібне.

Параметри у `[modules.<name>]` мають вищий пріоритет за сумісні ключі `alacritty.toml`.

```toml
[modules]
preset = "full"   # "full" (усі увімкнені) | "minimal" (лише VT-ядро + SHM-рендер)
```

| Модуль | Параметри (та значення за замовчуванням) | Призначення |
|---|---|---|
| `links` | `enabled=true`, `direct_click=true`, `ctrl_click=true`, `underline_on_hover=true`, `osc8=true`, `plain_urls=true` | Клікабельні URL (у т.ч. перенесені на кілька рядків) та OSC 8 |
| `hints` | `enabled=true`, `urls=true`, `paths=true`, `git_sha=true`, `ips=true`, `uuids=true`, `alphabet="asdfjklewcmpghruioqvbnxyz"`, `[[modules.hints.rules]]` | Клавіатурні підказки URL (`Ctrl+Shift+O`), QuickSelect (`Ctrl+Shift+U`) і власні regex-правила (`regex`, `action = "copy" \| "open" \| "command"`, `command` із плейсхолдером `{}`) |
| `search` | `enabled=true`, `regex=true`, `smart_case=true` | Пошук по історії (`Ctrl+Shift+F` / `Ctrl+Shift+B`). `regex=false` — лише звичайний текст, `smart_case=false` — регістр завжди важливий |
| `vi_mode` | `enabled=true` | Клавіатурна навігація й виділення (`Ctrl+Shift+Space`) |
| `command_palette` | `enabled=true`, `max_items=10` | Палітра команд (`Ctrl+Shift+P`) |
| `mux` | `enabled=true`, `tabs=true`, `splits=true`, `show_tab_bar="auto"`, `split_gap=2`, `unfocused_split_opacity=1.0` | Вкладки, спліт-панелі, zoom (`auto`/`always`/`never`) та приглушення неактивних сплітів |
| `scrollbar` | `enabled=false`, `width=6`, `auto_hide=true`, `min_thumb_px=24` | Опційна тонка смуга прокручування для історії (із перетягуванням мишею) |
| `shell_integration` | `enabled=true`, `prompt_jumps=true`, `copy_last_output=true`, `pipe_pager=""`, `auto_inject=false` | Мітки OSC 133 / OSC 7, стрибки між промптами, копіювання/пейджер виводу й автоінжекція скриптів (`bash`, `zsh`, `fish`, PowerShell `zterm.ps1`) |
| `notifications` | `enabled=true`, `osc9=true`, `osc99=true`, `osc777=true`, `progress_bar=true`, `long_command_sec=10`, `only_unfocused=true` | Системні сповіщення та смужка прогресу `OSC 9;4` (включно з Windows Taskbar `ITaskbarList3`) |
| `paste_guard` | `enabled=true`, `confirm_multiline=true`, `strip_escape=true` | Захист від небезпечної багаторядкової вставки |
| `graphics` | `enabled=true`, `kitty=true`, `sixel=true`, `max_memory_mb=64` | Kitty Graphics Protocol та Sixel |
| `boxdraw` | `enabled=true`, `box_drawing=true`, `block_elements=true`, `powerline=true` | Вбудовані рамки (`U+2500..257F`), блоки (`U+2580..259F`) і Powerline (`U+E0B0..E0BF`) |
| `ligatures` | `enabled=true` | Лігатури HarfBuzz |
| `color_emoji` | `enabled=true` | Кольорові емодзі (`FT_LOAD_COLOR` / BGRA-атлас) |
| `primary_selection` | `enabled=true`, `copy_on_select=true`, `middle_click_paste=true` | Wayland Primary Selection |
| `fractional_scale` | `enabled=true` | Дробове масштабування (`wp_fractional_scale_v1` + `wp_viewporter`) |
| `ime` | `enabled=true` | Введення IME (`zwp_text_input_v3`) |
| `appearance` | `enabled=true`, `opacity=1.0`, `opacity_cells=false`, `blur=false` | Прозорість та розмиття фону |
| `theme` | `enabled=true`, `mode="dark"`, `color_scheme_reporting=true` | Тема `dark`/`light`/`auto` (`org.freedesktop.portal.Settings`) та `CSI ?2031` / `CSI ?996n` |
| `ipc` | `enabled=true`, `standalone_socket=true` | IPC (Linux Unix-сокет / Windows Named Pipe) для `zterm msg` та `zterm-client` |
| `font_cache` | `enabled=true`, `max_idle_fonts=4`, `max_cached_glyphs=8192` | Спільний кеш шрифтів і гліфів між вікнами в `--server` |
| `renderer` | `enabled=true`, `backend="opengl"`, `row_cache=true`, `gamma_blending=false`, `frame_coalesce_lower_us=500`, `frame_coalesce_upper_us=8000` | Бекенд рендеру (`opengl`/`vulkan`/`shm`/`gpu`/`auto`), кеш рядків, гамма-змішування і коалесинг кадрів |
| `kitty_keyboard` | `enabled=true` | Протокол клавіатури Kitty (`CSI >u / <u / =u / ?u`) |

---

## 6. Прив'язки клавіш і миші

### Типові комбінації клавіш

| Комбінація | Дія |
|---|---|
| `Ctrl+Shift+C` / `Ctrl+Shift+V` / `Shift+Insert` | Копіювати / вставити |
| `Ctrl+Shift+P` | Command Palette |
| `Ctrl+Shift+O` | Підказки URL (відкриття посилань) |
| `Ctrl+Shift+U` | QuickSelect (URL, шляхи `file:line:col`, git SHA, IP, UUID) |
| `Ctrl+Shift+F` / `Ctrl+Shift+B` | Пошук вперед / назад |
| `Ctrl+Shift+Space` | Vi-режим |
| `Ctrl+Shift+Z` / `Ctrl+Shift+X` | Попередній / наступний промпт (OSC 133) |
| `Ctrl+Shift+Y` | Копіювати вивід останньої команди |
| `Ctrl+Shift+G` / `Ctrl+Shift+E` | Відкрити останній вивід / весь scrollback у `$PAGER`/`nvim` |
| `Ctrl+Shift+T` / `Ctrl+Shift+W` | Нова вкладка / закрити панель чи вкладку |
| `Ctrl+Tab` / `Ctrl+Shift+Tab` | Наступна / попередня вкладка |
| `Ctrl+Shift+D` / `Ctrl+Shift+R` | Спліт горизонтальний / вертикальний |
| `Ctrl+Shift+M` | Zoom поточної панелі |
| `Ctrl+Alt+B` | Увімкнути / вимкнути broadcast input (ввід у всі панелі вкладки) |
| `Alt+Shift+Стрілки` | Перехід між спліт-панелями |
| `Ctrl+Alt+Shift+Стрілки` | Змінити розмір активної панелі (або перетягнути межу мишею) |
| `Ctrl+Shift+A` / подвійний клік по вкладці | Перейменувати вкладку (порожній рядок скидає назву) |
| `Ctrl+Shift+I` | Закріпити / відкріпити вкладку (закріплені не закриваються `Ctrl+Shift+W`) |
| `Alt+Shift+PageUp` / `Alt+Shift+PageDown` | Перемістити вкладку ліворуч / праворуч (або перетягнути мишею) |
| `Ctrl+Shift+L` | Перемкнути тему dark / light |
| `Ctrl+Shift+K` | Вибрати / переглянути тему наживо (`Up/Down` — прев'ю, `Enter` — застосувати, `Esc` — скасувати) |
| `Ctrl+Shift+N` | Нова вкладка з профілю (`Shift+Enter` — нове вікно) |
| `Ctrl+,` | Графічний редактор конфігурації (живий попередній перегляд, перевірка, збереження, скасування) |
| `Ctrl+Shift+PageUp` / `Ctrl+Shift+PageDown` | Збільшити / зменшити непрозорість |
| `Ctrl+=` / `Ctrl+-` / `Ctrl+0` | Більший / менший / стандартний шрифт |
| `Shift+PageUp` / `Shift+PageDown` / `Shift+Home` / `Shift+End` | Прокрутка історії |
| `Alt+Enter` | Повноекранний режим |

### Користувацькі прив'язки

```toml
[[keyboard.bindings]]
key = "K"
mods = "Control|Shift"
mode = "~Alt|Vi"
action = "ScrollLineUp"

[[mouse.bindings]]
mouse = "Middle"
mods = "Control"
action = "Paste"
```

- `mods`: `Shift`, `Alt` (`Option`), `Control`, `Super` (`Command`), розділені `|`.
- `mode`: `AppCursor`, `AppKeypad`, `Alt`, `Vi`, `Search` (префікс `~` — заперечення).
- Доступні `action`: `None`, `ReceiveChar`, `Copy`, `Paste`, `ScrollPageUp`, `ScrollPageDown`, `ScrollHalfPageUp`, `ScrollHalfPageDown`, `ScrollLineUp`, `ScrollLineDown`, `ScrollToTop`, `ScrollToBottom`, `ScrollPrevPrompt`, `ScrollNextPrompt`, `ClearHistory`, `ClearSelection`, `ToggleViMode`, `SearchForward`, `SearchBackward`, `ShowUrls`, `QuickSelect`, `CommandPalette`, `CopyLastOutput`, `PipeLastOutput`, `PipeScrollback`, `NewTab`, `NewTabProfile`, `NewWindowProfile`, `ClosePane`, `NextTab`, `PrevTab`, `RenameTab`, `TogglePinTab`, `MoveTabLeft`, `MoveTabRight`, `SplitHorizontal`, `SplitVertical`, `FocusPaneLeft`, `FocusPaneRight`, `FocusPaneUp`, `FocusPaneDown`, `ResizePaneLeft`, `ResizePaneRight`, `ResizePaneUp`, `ResizePaneDown`, `TogglePaneZoom`, `ToggleTheme`, `ChooseTheme`, `ThemePicker`, `ConfigEditor`, `OpenConfigEditor`, `Settings`, `ReloadConfig`, `SaveSession`, `RestoreSession`, `DetachSession`, `IncreaseOpacity`, `DecreaseOpacity`, `ResetOpacity`, `IncreaseFontSize`, `DecreaseFontSize`, `ResetFontSize`, `ToggleFullscreen`, `ToggleMaximized`, `Minimize`, `CreateNewWindow`, `Quit`.
- Також замість `action` можна вказати `chars = "..."` або `command = { program = "...", args = [...] }`.

---

## 7. Прапори CLI та IPC (`zterm msg`)

### Прапори запуску (Linux)

```
zterm [опції] [-- <команда> [аргументи...]]
zterm [опції] -e <команда> [аргументи...]
```

| Прапор | Опис |
|---|---|
| `--config=<path>` | Вказати файл конфігурації |
| `--config-editor` | Відкрити графічний редактор конфігурації при запуску (або `zterm settings`) |
| `--check-config[=<path>]` | Перевірити TOML, імпорти, ключі та значення без відкриття вікна (повертає `0` або ненульовий код із `file:line: причина`) |
| `--shell=<prog>` | Оболонка для запуску (має пріоритет над конфігом і `$SHELL`) |
| `-d`, `--working-directory=<DIR>` | Початковий робочий каталог (підтримується в `zterm` і `zterm-client`) |
| `-W`, `--window-size-chars=<C>x<L>` | Початковий розмір вікна (напр. `100x30`) |
| `--history=<N>` | Ліміт рядків scrollback |
| `--renderer=opengl\|vulkan\|shm\|gpu\|auto` | Вибір рендер-бекенду (за замовчуванням OpenGL: `EGL/GLES2` з fallback на `wl_shm` на Linux; `OpenGL 3.3 Core` з fallback на `Vulkan` на Windows) |
| `--opacity=<0..1>` | Непрозорість фону |
| `--opacity-cells` | Також застосовувати прозорість до кольорових фонів клітинок |
| `--blur` | Увімкнути розмиття фону |
| `--theme=dark\|light\|auto` | Початкова тема (`auto` слухає системний портал) |
| `--server[=<sock>]` | Запустити фоновий демон зі спільним `FontCache` |
| `--client[=<sock>]` | Відкрити нове вікно у запущеному `--server` (швидший окремий бінарник: `zterm-client`) |
| `--attach=<NAME>` | Підключитися до іменованої постійної сесії (або створити її); псевдонім: `--session-name=<NAME>` |
| `--profile=<NAME>` | Запустити вікно з іменованого профілю `[profiles.<NAME>]` (працює з `--client`) |
| `--list-profiles` | Показати налаштовані профілі й вийти |
| `--latency-log` | Логувати затримку від клавіші до кадру (також `ZTERM_LATENCY_LOG=1`) |
| `--session=<path>` | Власний шлях до файлу сесії |
| `--restore-session[=<path>]` | Відновити збережену сесію при запуску (ігнорується, якщо задано команду) |
| `-v`, `--version` | Показати версію |

### IPC-керування (`zterm msg`)

Сокет автоматично береться з `--socket=...`, потім `$ZTERM_LISTEN_SOCKET`, потім стандартного сокета `--server`.

```bash
zterm msg ls
zterm msg modules
zterm msg module ligatures off
zterm msg module links toggle
zterm msg tabs
zterm msg profiles
zterm msg themes
zterm msg install-theme <path> [name]
zterm msg new-window [--profile=NAME] [--cwd=DIR] [cmd...]
zterm msg new-tab [--profile=NAME] [--cwd=DIR] [cmd...]
zterm msg rename-tab [title...]
zterm msg pin-tab [on|off|toggle]
zterm msg move-tab left|right|<index>
zterm msg split horizontal|vertical [--cwd=DIR]
zterm msg resize-pane left|right|up|down [step]
zterm msg broadcast [on|off|toggle]
zterm msg close-pane
zterm msg set-theme dark|light|auto|<name>
zterm msg set-opacity 0.82
zterm msg set-font-size 12.5
zterm msg font-rendering [antialias=...] [hinting=...] [thickness=...] [contrast=...] [gamma_blending=on|off]
zterm msg config-editor open|close|cancel|revert|validate|save|status|set <key> <value>
zterm msg send-text "ls -la\n"
zterm msg get-text
zterm msg notify "Заголовок" "Текст повідомлення"
zterm msg reload-config
zterm msg latency
zterm msg save-session [path]
zterm msg restore-session [path]
zterm msg sessions
zterm msg detach [name]
zterm msg attach <name>
zterm msg kill-session <name>
```
