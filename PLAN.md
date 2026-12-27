# План zterm

Мета: усі можливості Alacritty і більше, без втрати швидкодії, з повністю модульною архітектурою.

## Правила

- Спільні модулі не залежать від ОС. Нова функція спершу з'являється в них.
- **Кожна функція — окремий модуль**, який можна налаштовувати або повністю вимикати в конфігу (`~/.config/zterm/zterm.toml`, створюється автоматично під час першого запуску) без накладних витрат у вимкненому стані. Повний довідник: [docs/CONFIG.md](docs/CONFIG.md), приклад: [docs/zterm.example.toml](docs/zterm.example.toml).
- Платформа й рендер підставляються під час компіляції, без віртуальних викликів у гарячих місцях.
- Кожна зміна в ядрі чи рендері перевіряється бенчмарком до і після.
- Тести мають проходити на Windows і Linux.

## Модульна архітектура (`[modules]`)

Усі підсистеми описані в `src/config/modules.zig` і мають власний прапор `enabled = true|false` та тонкі параметри. Можна вибрати базовий пресет (`preset = "full"` або `preset = "minimal"`), а далі точково увімкнути або вимкнути потрібні модулі:

```toml
[modules]
preset = "minimal"          # вимикає всі опційні модулі, лишаючи чисте VT-ядро + SHM-рендер

[modules.links]
enabled = true
direct_click = true         # прямий клік без Ctrl (на активному вікні без drag)
ctrl_click = true

[modules.graphics]
enabled = true
kitty = true
sixel = false               # вимкнути лише Sixel
max_memory_mb = 32
```

Живе керування без перезапуску через IPC:
- `zterm msg modules` — показати стан усіх модулів (`on`/`off`).
- `zterm msg module <name> on|off|toggle` — увімкнути, вимкнути або перемкнути модуль на льоту.

| Модуль | Секція конфігу | Ключові параметри |
|---|---|---|
| `links` | `[modules.links]` | `enabled`, `direct_click`, `ctrl_click`, `underline_on_hover`, `osc8`, `plain_urls` |
| `hints` | `[modules.hints]` | `enabled`, `urls`, `paths`, `git_sha`, `ips`, `uuids`, `alphabet` |
| `search` | `[modules.search]` | `enabled`, `regex`, `smart_case` |
| `vi_mode` | `[modules.vi_mode]` | `enabled` |
| `command_palette` | `[modules.command_palette]` | `enabled`, `max_items` |
| `mux` | `[modules.mux]` | `enabled`, `tabs`, `splits`, `show_tab_bar` (`auto`/`always`/`never`), `split_gap`, `unfocused_split_opacity` |
| `scrollbar` | `[modules.scrollbar]` | `enabled`, `width`, `auto_hide`, `min_thumb_px` |
| `shell_integration` | `[modules.shell_integration]` | `enabled`, `prompt_jumps`, `copy_last_output`, `pipe_pager`, `auto_inject` |
| `notifications` | `[modules.notifications]` | `enabled`, `osc9`, `osc99`, `osc777`, `progress_bar`, `long_command_sec`, `only_unfocused` |
| `paste_guard` | `[modules.paste_guard]` | `enabled`, `confirm_multiline`, `strip_escape` |
| `graphics` | `[modules.graphics]` | `enabled`, `kitty`, `sixel`, `max_memory_mb` |
| `boxdraw` | `[modules.boxdraw]` | `enabled`, `box_drawing`, `block_elements`, `powerline` |
| `ligatures` | `[modules.ligatures]` | `enabled` |
| `color_emoji` | `[modules.color_emoji]` | `enabled` |
| `primary_selection` | `[modules.primary_selection]` | `enabled`, `copy_on_select`, `middle_click_paste` |
| `fractional_scale` | `[modules.fractional_scale]` | `enabled` |
| `ime` | `[modules.ime]` | `enabled` |
| `appearance` | `[modules.appearance]` | `enabled`, `opacity`, `opacity_cells`, `blur` |
| `theme` | `[modules.theme]` | `enabled`, `mode` (`dark`/`light`/`auto`), `color_scheme_reporting` |
| `ipc` | `[modules.ipc]` | `enabled`, `standalone_socket` |
| `font_cache` | `[modules.font_cache]` | `enabled`, `max_idle_fonts`, `max_cached_glyphs` |
| `renderer` | `[modules.renderer]` | `enabled`, `backend` (`shm`/`gpu`/`auto`/`vulkan`/`opengl`), `row_cache`, `frame_coalesce_lower_us`, `frame_coalesce_upper_us` |
| `kitty_keyboard` | `[modules.kitty_keyboard]` | `enabled` |

## Зроблено

- [x] VT-парсер із SIMD, UTF-8, широкі та комбіновані символи
- [x] Екран та історія в кільцевому буфері, перенесення рядків при зміні розміру
- [x] SGR, 24-бітні кольори, стилі підкреслення, OSC 8 і 52, синхронізований вивід
- [x] Windows: OpenConsole (`zig build openconsole`, із fallback на ConHost), OpenGL 3.3 Core (за замовчуванням) + Vulkan, Kitty Graphics & Sixel, DirectWrite (кольорові емодзі, лігатури, запасні шрифти), IME, авто-тема (`AppsUseLightTheme`), повний CLI-паритет
- [x] `zterm.toml` / `alacritty.toml` з імпортом, автовизначення оболонки (`$SHELL` / `ZTERM_SHELL` / `pwsh.exe`), прив'язки клавіш, автоматичне перезавантаження конфігу на Linux (`inotify`) і Windows та `zterm --check-config`
- [x] Виділення: просте, слово, рядок, блок
- [x] Повністю модульна архітектура (`[modules]` / `preset = "full" | "minimal"` / живе `zterm msg module`)

## 1. Спільний модуль `app`

- [x] Винести з `main.zig` прокрутку, виділення, дії та обробку подій
- [x] Лишити в `main.zig` тільки вікно Win32 і цикл повідомлень

## 2. Решта можливостей Alacritty

- [x] Пошук в історії з регулярними виразами (smart-case літерал + базовий regex)
- [x] Vi-режим
- [x] Підказки (hints) і відкриття URL без OSC 8 (прямий клік, Ctrl+клік, `Ctrl+Shift+O`)
- [x] Прив'язки з полем `mode`, прив'язки миші
- [x] Протокол клавіатури kitty (стан і кодування клавіш)
- [x] Прозорість і розмиття вікна (`opacity`, `opacity_cells`, `Ctrl+Shift+PageUp/PageDown`, `ext-background-effect-v1` на Wayland, Mica/Acrylic + layered alpha на Windows)
- [x] Вбудовані символи рамок, блоків (U+2500..U+259F) і Powerline (U+E0B0..U+E0BF)
- [x] Вікно IME біля курсора (`zwp_text_input_v3` preedit/commit)
- [x] Окремі шрифти для жирного й курсиву, `font.offset` (Linux + Windows)
- [x] Дзвінок (`[bell]`: `duration`, `color`, `command`)
- [x] Решта дрібних параметрів `alacritty.toml` (`draw_bold_text_with_bright_colors`, `colors.cursor.text`, `colors.vi_mode_cursor`, `colors.dim`, `cursor.thickness`, `cursor.vi_mode_style`, `cursor.blink_timeout`, `font.glyph_offset`, `font.builtin_box_drawing`, `font.*.style`, `window.decorations`, `window.class`, `mouse.hide_when_typing`, `terminal.osc52`)

## 3. Понад Alacritty

- [x] Вкладки (`Ctrl+Shift+T`, `Ctrl+Tab`, `Ctrl+Shift+Tab`)
- [x] Спліт-панелі та zoom (`Ctrl+Shift+D`, `Ctrl+Shift+R`, `Ctrl+Shift+M`, `Alt+Shift+стрілки`, `Ctrl+Shift+W`)
- [x] Command Palette (`Ctrl+Shift+P`) із нечітким пошуком усіх дій
- [x] Розширені Hints / QuickSelect (`Ctrl+Shift+U`): URL, шляхи `file:line:col`, git SHA, IPv4/IPv6, UUID
- [x] Швидкі дії з виводом останньої команди (`OSC 133;D`): `Ctrl+Shift+Y` (копіювати), `Ctrl+Shift+G` / `Ctrl+Shift+E` (пейджер/редактор)
- [x] Сповіщення (`OSC 9`, `OSC 99`, `OSC 777` + таймер довгих команд) і смужка прогресу (`OSC 9;4`)
- [x] Захист від небезпечного багаторядкового paste без `bracketed paste`
- [x] Лігатури (HarfBuzz із fast-path для звичайного тексту)
- [x] ZWJ-послідовності, модифікатори тону шкіри та кольорові емодзі (BGRA-атлас `FT_LOAD_COLOR`)
- [x] Зображення: Kitty Graphics Protocol (RGBA/RGB/zlib/PNG/chunked/t=f,t) і Sixel
- [x] Перемикання теми (`Ctrl+Shift+L`) і `CSI ?2031` / `CSI ?996n` color-scheme reporting
- [x] Primary Selection (`zwp_primary_selection_v1`), Fractional Scaling (`wp_fractional_scale_v1` + `wp_viewporter`)
- [x] IPC / Remote Control (`zterm msg ...`)
- [x] Власні regex-правила QuickSelect (`[[modules.hints.rules]]`: `copy` / `open` / `command`)
- [x] Опційне gamma-коректне змішування шрифтів (`gamma_blending`, вимкнено за замовчуванням)
- [x] Збереження та відновлення вкладок, розташування панелей і робочих каталогів (`save-session` / `restore-session` / `general.save_session`)

## 4. Швидкодія

- [x] Виміряти затримку від клавіші до появи символу (`--latency-log`, `zterm msg latency`, `scripts/bench-latency.sh`)
- [x] Перебудовувати лише змінені рядки кадру
- [x] Прискорити кирилицю та CJK у ядрі
- [x] Таймер коалесингу кадрів (`delayed-render`) і daemon-режим (`--server` / `--client`) на Linux
- [x] Спільний `FontCache` + кеш гліфів між вікнами в `--server`
- [x] Опційний GPU-бекенд на Linux (OpenGL/EGL за замовчуванням, fallback і `--renderer=shm` на `wl_shm`)
- [x] Перевірити новіший ConPTY з Windows Terminal (OpenConsole loader + `scripts/fetch-openconsole.ps1`)

## 5. Linux

- [x] Вікно та ввід: Wayland (`xdg-shell`, `xdg-decoration`, `xkbcommon`, буфер обміну, primary selection, fractional scale, IME, blur, миша)
- [x] Рендер: `wl_shm` із damage-трекінгом та опційний EGL/GLES2
- [x] Шрифти: FreeType, fontconfig, HarfBuzz, кольорові емодзі
- [x] Вибір згладжування через `font.antialias` (`grayscale` за замовчуванням, `lcd`, `none`)

## 6. Наступні етапи розробки

### Високий пріоритет

1. **Конфігурація на Linux**
   - [x] Реалізувати `general.live_config_reload` для основного файлу й імпортів, зокрема коли редактор замінює файл під час збереження. Перевірка на Wayland підтвердила, що відкрите вікно зберігає старий колір після зміни конфігу.
   - [x] Застосовувати зміни модулів у всіх відкритих панелях під час автоматичного та ручного перезавантаження. У разі помилки зберігати останню робочу конфігурацію.
   - [x] Додати `zterm --check-config` із підтримкою `--config=PATH`. Перевіряти TOML, імпорти, назви й значення параметрів без відкриття вікна. Для помилок виводити файл, рядок і причину та повертати ненульовий код завершення.

2. **Кольори й відступи**
   - [x] Додати `[colors.selection]` з полями `foreground` і `background`. За відсутності налаштувань зберегти інверсію кольорів. Перевірити білий текст на зеленому тлі, як у темі foot.
   - [x] Винести кольори вкладок, рамок панелей, збігів пошуку та палітри команд у налаштування світлої й темної тем.
   - [x] Реалізувати `window.dynamic_padding` на Wayland. Рівномірно розподіляти вільні пікселі навколо сітки й перевірити точність виділення мишею за масштабу 100% та 125%.

3. **Панелі й вкладки**
   - [x] Дозволити змінювати розміри панелей клавіатурою та перетягуванням межі мишею. Перевірити вкладені поділи й відновлення пропорцій із файлу сесії.
   - [x] Додати перейменування, закріплення й перетягування вкладок зі збереженням порядку та назв у сесії.

### Середній пріоритет

4. **Постійні сесії**
   - [x] Додати від'єднання від іменованої сесії та повторне підключення через `--server` / `--client`. Поки працює сервер, після закриття клієнта мають зберігатися PTY, запущені процеси, історія й розташування панелей.

5. **Профілі, теми й шрифти**
   - [x] Додати іменовані профілі для розробки, SSH та адміністративних задач із вибором оболонки, каталогу, шрифту й теми для нового вікна або вкладки.
   - [x] Реалізувати встановлення, попередній перегляд і перемикання тем без перезапуску.
   - [x] Додати налаштування хінтингу, товщини штрихів і контрастності тексту. Перевірити їх разом із `font.antialias` та `gamma_blending`.
   - [x] Створити графічний редактор конфігурації з попереднім переглядом, перевіркою змін і можливістю скасування.

### Швидкодія та стабільність

6. **Вимірювання й оптимізація**
   - [x] Профілювати обробку дуже коротких рядків. У тесті `short` на віртуальному Wayland-дисплеї за масштабу 125% медіани трьох прогонів по 16 МіБ становили 7,22 МіБ/с для zterm і 7,27 МіБ/с для foot. Порівняти також процесорний час.
   - [x] Скоротити час запуску оболонки. Окремо вимірювати час до старту дочірнього процесу та до першого кадру в автономному й серверному режимах.
   - [x] Порівняти енергоспоживання SHM та GPU на ноутбуці у спокої, під час набору тексту й безперервного прокручування за однакових умов.
   - [x] Автоматизувати перевірку регресій пропускної здатності, затримки, часу запуску й пікової пам'яті. Зберігати результати повторних запусків разом із параметрами середовища.
   - [x] Провести багатогодинний тест із потоком логів, відкриттям і закриттям панелей та змінами конфігу. Відстежувати використання пам'яті, кількість файлових дескрипторів і затримки.

7. **Подальші покращення (Wayland UX, VT-стандарти, Windows-паритет та пакування)**
   - [x] Wayland `wp-cursor-shape-v1`, `xdg-activation-v1`, `xdg-toplevel-icon-v1` та Drag-and-Drop (`text/uri-list` / `text/plain`).
   - [x] Автовизначення системної теми (`theme.mode = "auto"` через `org.freedesktop.portal.Settings`).
   - [x] Скрипти `shell-integration` (`bash`, `zsh`, `fish`) з опційним `auto_inject`, `terminal.term` і `terminfo` (`zterm`, `zterm-direct`).
   - [x] `--working-directory` / `-d` у `zterm`, `zterm-client` та `--cwd` у `zterm msg`.
   - [x] Unicode Grapheme Clustering (`CSI ?2027`) та In-Band Window Resize (`CSI ?2048`).
   - [x] Опційний скролбар (`[modules.scrollbar]`), приглушення неактивних сплітів (`unfocused_split_opacity`) і broadcast input (`Ctrl+Alt+B` / `zterm msg broadcast`).
   - [x] Windows-паритет у `src/main.zig`: `mux`, `ConfigEditor`, профілі, теми, сесії, скролбар, приглушення сплітів, broadcast input, Drag-and-Drop (`WM_DROPFILES`).
   - [x] Оновлені completions (`zterm` + `zterm-client`), `zterm.desktop` (`zterm-client`), man-сторінки (`zterm(1)`, `zterm.toml(5)`), `README.md`, `docs/CONFIG.md`, `docs/zterm.example.toml` і `aur/PKGBUILD`.

8. **Кросплатформний паритет, спільний Vulkan і релізні архіви**
   - [x] PowerShell `shell-integration` (`extra/shell-integration/zterm.ps1` для Windows PowerShell 5.1 та `pwsh` 7+), Windows `auto_inject`, декодування `OSC 7` і наслідування CWD у нових вкладках/сплітах.
   - [x] Нативний Windows UI: багаторозмірна іконка `extra/zterm.ico` (`scripts/gen-ico.py` + `src/win/zterm.rc`), Taskbar Progress (`OSC 9;4` через `ITaskbarList3`) і сповіщення (`Shell_NotifyIconW`).
   - [x] ZWJ/skin-tone кластери емодзі DirectWrite (`rasterizeCluster` + спільний `render.putCluster` з кешем) і налаштування `font.antialias` / `font.hinting` / `font.thickness` на Windows.
   - [x] Windows Named Pipe IPC (`src/win/server.zig`, `--server`, `--client`, `--attach`, `zterm msg`, standalone `ZTERM_LISTEN_SOCKET`) та легкий консольний `zterm-client.exe` (`src/win/client_main.zig`).
   - [x] Спільний бекенд Vulkan 1.0 (`src/vk/api.zig`, `src/vk/renderer.zig`, SPIR-V шейдери) для Windows (`VK_KHR_win32_surface`) і Linux Wayland (`VK_KHR_wayland_surface`, динамічний `libvulkan.so.1`, `--renderer=vulkan`).
   - [x] Релізні архіви для **Windows** (`scripts/package-windows.ps1`: `.zip` із `zterm.exe`, `zterm-client.exe`, свіжим `OpenConsole`, `shell-integration/zterm.ps1` і `.sha256`) та **Linux** (`scripts/package-linux.sh`: `.tar.gz` із `zterm`, `zterm-client`, `install.sh`, completions, man-сторінками, `terminfo` і `.sha256`), автоматизовані через `.github/workflows/release.yml`.
   - [x] Windows DSR-бар'єрний бенчмарк (`scripts/bench-win.ps1`) і Windows soak-тест (`scripts/soak-win.ps1` для OpenGL і Vulkan + `VK_LAYER_KHRONOS_validation`).

## 9. Почергове тестування всіх можливостей на реальній зібраній програмі

Мета: знайти баги й непрацюючі функції, яких не ловлять unit-тести. Приклад із 0.1.2: вставка власного тексту вішала термінал, а `Ctrl+Shift+C/V` не працювали в українській розкладці, хоча всі тести проходили.

### Правила

- Перевіряється **релізна збірка** (пакет `zterm-git` на Linux, архів `.zip` на Windows), а не лише `zig build test`.
- Пункти проходяться по черзі. Пункт закривається, лише коли функцію реально виконано й результат видно (екран, вміст буфера, байти в PTY, вивід `zterm msg`).
- Кожен пункт перевіряється на Linux (Wayland) і Windows 11, якщо не вказано інше. Клавіатурні пункти: у розкладках `us` і `ua`.
- Для кожної функції перевіряється також вимкнений стан модуля (`enabled = false`) і перемикання наживо (`zterm msg module <name> toggle`).
- Знайдений баг: записати в таблицю нижче, виправити, за можливості додати регресійний тест, повторити пункт.

### Черга — Windows 11

1. **Запуск і CLI**
   - [x] Перший запуск без конфігу (створення `zterm.toml`), запуск із `.lnk`-ярлика та з іншого термінала.
   - [x] Усі прапори з `--help`, `--check-config` на правильному й зламаному файлі (`zterm.example.toml`, імпорти, синтаксис, діапазони), `init-config`, `theme`, `--list-profiles` (без автостворення конфігу).
   - [x] Оболонки: `cmd`, Windows PowerShell 5.1. Закриття вікна й завершення оболонки без залишкових процесів.
   - [ ] Оболонка `pwsh` 7+ (не встановлена на тестовому ПК).
2. **Клавіатура та IME**
   - [x] Типові комбінації з `docs/CONFIG.md` у розкладках `us` і `ua`, `Ctrl+літера`, `Alt+літера`, `AltGr` (`ґ`, `€`, `é`), мертві клавіші (`us-intl`).
   - [x] Автоповтор, зокрема коли модифікатор відпущено раніше за літеру (`Shift+A`, `Ctrl+A`).
   - [x] Функціональні клавіші та протокол kitty (`CSI >1u`, `>3u`, `>11u`, `?u`, `<u`, `:2`/`:3`, вимкнення й живий toggle модуля).
   - [x] Користувацькі прив'язки з `mode` (`Alt`, `~Alt`, `AppCursor`) та прив'язки миші.
   - [ ] Інтерактивний CJK IME (preedit/commit, позиція вікна кандидата) та TUI-програми `nvim`, `htop`, `tmux`, `fish`.
3. **Буфер обміну й виділення**
   - [x] Копіювання та вставка (`Ctrl+Shift+C/V`, `Ctrl+Insert`, `Shift+Insert`): zterm → zterm (вкл. `ua`), zterm → інша програма, інша програма → zterm, між двома вікнами; `vi`-режим `y`.
   - [x] Виділення: просте, слово, рядок, блок, через прокрутку й перенесені рядки. Кирилиця, емодзі, великий текст (1,1 МіБ).
   - [x] `save_to_clipboard` (увімкнено за замовчуванням), OSC 52 (запис, `Disabled`, читання `CopyPaste` / блокування в `OnlyCopy`), Paste Guard (усі три варіанти, `strip_escape`, живий toggle).
   - [ ] Drag-and-Drop файлів і тексту з Провідника Windows (`WM_DROPFILES` / OLE).
4. **Екран і сумісність VT**
   - [x] VT-запити (`DSR 6n`, `DA1/DA2`, `XTVERSION`, `DECRQM`), 24-бітні кольори, стилі підкреслення, широкі й комбіновані символи, альтернативний екран, `DECSTBM`.
   - [x] Зміна розміру вікна з довгими рядками (reflow), історія та прокрутка, скролбар (клік + живий toggle).
   - [x] SGR-миша (`?1000`, `?1003`, `?1006`, `Shift`-обхід); режими `CSI ?2026`, `?2027`, `?2031`, `?2048`.
   - [ ] `vttest`, миша у `nvim`, `htop`, `tmux`, `mc` (не встановлені на тестовому ПК).
5. **Шрифти й рендер**
   - [x] Кожен рендер окремо: `opengl`, `vulkan`, `gpu`, `auto`, `shm` (fallback).
   - [x] Жирний, курсив, запасні шрифти, лігатури, кольорові та ZWJ-емодзі, рамки, Powerline + живі toggle модулів.
   - [x] `antialias`, `hinting`, `thickness`, `contrast`, `gamma_blending`, зміна розміру шрифту (`set-font-size`).
   - [x] Повноекранний режим (`Alt+Enter`).
   - [ ] Масштаб 100%, 125%, 150%, 200% та перенесення вікна між моніторами.
6. **Графіка**
   - [x] Kitty Graphics (query, PNG, RGB/RGBA, chunked, `t=f`, `t=t` з автовидаленням, обрізання, видалення) і Sixel на **OpenGL** і **Vulkan**.
   - [x] Зображення під час прокрутки, у сплітах і під оверлеями, ліміт `max_memory_mb`, незалежні прапори `kitty`/`sixel` і живий toggle.
7. **Вкладки й панелі**
   - [x] Створення, закриття, перемикання, перейменування, закріплення та переміщення вкладок.
   - [x] Спліти: поділ, фокус, зміна розміру клавіатурою й мишею (перетягування межі), zoom, broadcast input, живий toggle `mux`.
8. **Пошук і навігація**
   - [x] Пошук уперед/назад, regex, кирилиця, довга історія, живий toggle `search`.
   - [x] Vi-режим (рух, `$` / `Shift+4`, виділення, копіювання) у розкладках `us` і `ua`, живий toggle `vi_mode`.
   - [x] Посилання (URL hints `Ctrl+Shift+O`), QuickSelect (укл. власне regex-правило `TICKET-9876`), Command Palette (`New Tab`, `Toggle Theme`), живі toggle `hints`/`command_palette`.
9. **Shell integration і сповіщення**
   - [x] PowerShell 5.1: `auto_inject` (`zterm.ps1`), успадкування каталогу (`OSC 7`), `OSC 133`, копіювання останнього виводу (`Ctrl+Shift+Y`), пейджер (`Ctrl+Shift+G`), перехід між промптами, живий toggle `shell_integration`.
   - [x] `OSC 9`, `99`, `777`, `OSC 9;4`, `zterm msg notify`, `[bell]` із зовнішньою командою, живий toggle `notifications`.
10. **Теми, конфіг і редактор**
    - [x] Світла, темна й іменовані теми, прев'ю тем (`Ctrl+Shift+K` + `Esc` відкат), прозорість (`WS_EX_LAYERED`) і toggle `appearance`.
    - [x] `ConfigEditor` (`Ctrl+,`): зміна, перевірка, збереження зі збереженням коментарів, скасування.
    - [x] Живе перезавантаження основного й імпортованого файлів (`configStamp`), fallback на битому TOML, пресети `full` і `minimal`.
11. **Сесії, профілі, IPC**
    - [x] Збереження й відновлення вкладок (`save-session`/`restore-session`), профілі (`--profile`, `Ctrl+Shift+N`, `zterm msg profiles`).
    - [x] `--server`, `--client`, `zterm-client.exe`, `--attach`, від'єднання (`Ctrl+Shift+Q`) і повторне підключення з живим процесом, захист від дубліката, `kill-session`.
    - [x] Аудит 26 команд `zterm msg` із правильними та хибними аргументами (вкл. `modules` / `module`).
12. **Встановлення та стабільність**
    - [x] Релізний `.zip`: вміст архіву, SHA-256, вбудована іконка, синтаксис `zterm.ps1`, валідний `zterm.example.toml`, короткий soak-тест на OpenGL і Vulkan без росту GDI/USER/Handles.
    - [ ] День звичайної роботи, сон/пробудження, зміна монітора; пам'ять і дескриптори без росту.

### Черга — Linux (Wayland)

1. **Запуск і CLI**
   - [ ] Перший запуск без конфігу (створення `zterm.toml`), запуск із `.desktop`-файлу та з іншого термінала.
   - [ ] Усі прапори з `--help`, `--check-config` на правильному й зламаному файлі, `init-config`, `theme`, `--list-profiles` (без автостворення конфігу).
   - [ ] Оболонки: `bash`, `zsh`, `fish`. Закриття вікна й завершення оболонки.
2. **Клавіатура та IME**
   - [ ] Усі типові комбінації з `docs/CONFIG.md` у розкладках `us` і `ua`, `Ctrl+літера`, `Alt+літера`, `AltGr`, мертві клавіші.
   - [ ] Автоповтор, зокрема коли модифікатор відпущено раніше за літеру.
   - [ ] Функціональні клавіші та протокол kitty у `nvim`, `htop`, `tmux`, `fish`.
   - [ ] Користувацькі прив'язки з `mode` та прив'язки миші, IME (`zwp_text_input_v3` preedit/commit, позиція вікна).
3. **Буфер обміну й виділення**
   - [ ] Копіювання та вставка (`Ctrl+Shift+C/V`, `Ctrl+Insert`, `Shift+Insert`): zterm → zterm, zterm → інша програма, інша програма → zterm, між двома вікнами.
   - [ ] Виділення: просте, слово, рядок, блок, через прокрутку й перенесені рядки. Кирилиця, емодзі, великий текст (понад 1 МіБ).
   - [ ] Primary selection і середня кнопка миші, `save_to_clipboard` (`true` за замовчуванням), OSC 52 (запис + читання), Paste Guard (усі три варіанти).
   - [ ] Drag-and-Drop файлів і тексту (`text/uri-list` / `text/plain`).
4. **Екран і сумісність VT**
   - [ ] `vttest`, 24-бітні кольори, стилі підкреслення, широкі й комбіновані символи, альтернативний екран.
   - [ ] Зміна розміру вікна з довгими рядками, історія та прокрутка, скролбар.
   - [ ] Миша в `nvim`, `htop`, `tmux`, `mc`; режими `CSI ?2026`, `?2027`, `?2031`, `?2048`.
5. **Шрифти й рендер**
   - [ ] Кожен рендер окремо: `opengl`, `vulkan`, `shm`, `auto` та fallback, якщо бекенд недоступний.
   - [ ] Жирний, курсив, запасні шрифти, лігатури, кольорові та ZWJ-емодзі, рамки, Powerline.
   - [ ] `antialias`, `hinting`, `thickness`, `contrast`, `gamma_blending`, зміна розміру шрифту.
   - [ ] Масштаб 100%, 125%, 150%, 200%, перенесення вікна між моніторами, повноекранний режим.
6. **Графіка**
   - [ ] Kitty Graphics (PNG, RGB/RGBA, chunked, файл, обрізання, видалення) і Sixel на кожному рендері (`shm`, `opengl`, `vulkan`).
   - [ ] Зображення під час прокрутки, у сплітах і під оверлеями, ліміт `max_memory_mb`.
7. **Вкладки й панелі**
   - [ ] Створення, закриття, перемикання, перейменування, закріплення та перетягування вкладок.
   - [ ] Спліти: вкладені поділи, фокус, зміна розміру клавіатурою й мишею, zoom, приглушення, broadcast input.
8. **Пошук і навігація**
   - [ ] Пошук уперед/назад, regex, smart-case, кирилиця, довга історія.
   - [ ] Vi-режим (рух, `$` / `Shift+4`, виділення, копіювання), зокрема в розкладці `ua`.
   - [ ] Посилання (OSC 8, звичайні й багаторядкові URL), QuickSelect з усіма типами та власними правилами, Command Palette (кожна дія).
9. **Shell integration і сповіщення**
   - [ ] `bash`, `zsh`, `fish`: `auto_inject`, перехід між промптами, копіювання останнього виводу, пейджер, успадкування каталогу.
   - [ ] `OSC 9`, `99`, `777`, таймер довгих команд, `OSC 9;4`, `[bell]`.
10. **Теми, конфіг і редактор**
    - [ ] Світла, темна й авто-тема (`xdg-desktop-portal`), встановлення та прев'ю тем, прозорість і розмиття (`ext-background-effect-v1`).
    - [ ] `ConfigEditor`: кожне поле змінюється, перевіряється, зберігається й скасовується; коментарі у файлі не губляться.
    - [ ] Кожен параметр із `docs/CONFIG.md` справді щось змінює. Живе перезавантаження (`inotify`), імпорти, поведінка при помилці.
    - [ ] Пресети `full` і `minimal`, кожен модуль увімкнено/вимкнено.
11. **Сесії, профілі, IPC**
    - [ ] Збереження й відновлення вкладок, пропорцій панелей і каталогів. Профілі у вікні та вкладці.
    - [ ] `--server`, `--client`, `zterm-client`, `--attach`, від'єднання й повторне підключення з живими процесами, `systemd`-сервіс.
    - [ ] Кожна команда `zterm msg` з правильними та хибними аргументами.
12. **Встановлення та стабільність**
    - [ ] Чисте встановлення, оновлення й видалення: `zterm-git`, `install.sh` із `.tar.gz`. Completions, man, `terminfo`, іконка.
    - [ ] День звичайної роботи, сон/пробудження, зміна монітора, перезапуск композитора; пам'ять і дескриптори без росту.

### Знайдені проблеми

| № | Пункт | ОС / рендер | Як відтворити | Очікувано / фактично | Статус |
|---|---|---|---|---|---|
| 1 | 9.1 / IPC | Windows 11 | `zterm msg modules` / `zterm msg module links toggle` | Список і живе перемикання модулів / `unknown command: modules` | Виправлено (Win11 перевірено) |
| 2 | 9.1 / CLI | Windows 11 | `zterm --list-profiles` за відсутності конфігу | Лише вивід профілів без запису на диск / створювався `zterm.toml` | Виправлено (Win11 перевірено) |
| 3 | 9.1 / CLI | Windows 11 / Linux | `zterm --nonexistent-flag` (або `zterm-client --bad`) | Помилка `unknown option` і код 1 / спроба запуску прапора як команди (`CreateProcess`) | Виправлено (Win11 перевірено) |
| 4 | 9.2 / Kitty | Windows 11 | `CSI >3u` / `CSI >11u`, автоповтор і відпускання клавіші | Події `:2` (repeat) і `:3` (release) / відправлявся лише `press` без `WM_KEYUP` та біта 30 `lParam` | Виправлено (Win11 перевірено) |
| 5 | 9.2 / Kitty | Windows 11 / Linux | `CSI >1u`, далі `zterm msg module kitty_keyboard toggle`, натиснути `Esc` | Звичайний `\x1b` після вимкнення модуля / усе ще кодувався `\x1b[27u` | Виправлено (Win11 перевірено) |
| 6 | 9.3 / OSC 52 | Windows 11 / Linux | `terminal.osc52 = "CopyPaste"`, вивести `\x1b]52;c;?\x07` | Повернення буфера обміну в base64 / `e.clipboard_get` не оброблявся (порожня відповідь) | Виправлено (Win11 перевірено) |
| 7 | 9.8 / Vi-режим | Windows 11 / Linux | Vi-режим у розкладці `ua`, натиснути `Shift+4` (`$`) | Перехід у кінець рядка / у розкладці `ua` `Shift+4` дає `;` замість `$` і не спрацьовує | Виправлено (Win11 перевірено) |
| 8 | 9.10 / Live reload | Windows 11 | Змінити файл із `import = [...]` при `live_config_reload = true` | Автоматичне перезавантаження імпортованого файлу / `checkConfig` перевіряв лише `mtime` основного файлу | Виправлено (Win11 перевірено) |
| 9 | 9.9 / Shell integration | Windows 11 | `Ctrl+Shift+G` (`PipeLastOutput`) на короткому виводі без `pipe_pager` | Відкрити нову вкладку з виводом / `more < file` миттєво закривався до перегляду | Виправлено (Win11 перевірено) |
| 10 | 9.11 / Сесії | Windows 11 | `--server` + `--attach=name`, натиснути `Ctrl+Shift+Q` (від'єднання) | Сховати вікно зі збереженням PTY у `detached` / `fx.detach_session` не оброблявся в `applyEffects`, а повторний `--attach` створював дублікат вікна | Виправлено (Win11 перевірено) |
| 11 | VT / DECXCPR | Усі ОС | `CSI 2;4 r`, `CSI ?6 h`, `CSI 10;3 H`, `CSI ?6 n` | Відповідь `CSI ?3;3 R` відносно `top` (як `CSI 6 n`) / поверталась абсолютна координата рядка без урахування `DECOM` | Виправлено (тест `vt_compliance_tests.zig`) |
| 12 | VT / DECSTR | Усі ОС | `CSI 2;4 r`, `CSI ?6 h`, `DECSC`, `CSI ! p`, `DECRC` | Скидання `pending`/`zwj_pending`/`ri_pending`, `origin` і збереженого курсора активного екрана / ці прапорці та `saved` не скидалися | Виправлено (тест `vt_compliance_tests.zig`) |
| 13 | VT / DECALN | Усі ОС | `CSI 2;4 r`, `CSI ?6 h`, `ESC # 8` | Скидання полів прокрутки, `DECOM` і прапорців графем при заповненні `'E'` / залишалися старі `top`/`bot`/`origin` | Виправлено (тест `vt_compliance_tests.zig`) |
| 14 | Parser / OSC 52 | Усі ОС | `CSI ! 5 p`, `CSI 1  q`, `ESC ! # 8`, `\x1b]52;c;!!!\x07` | Некоректні проміжні байти ECMA-48 ігноруються; битий base64 у OSC 52 очищає буфер / приймалися `param` після `inter`, подвійні `inter` та залишався resize-сміттєвий буфер | Виправлено (тест `vt_compliance_tests.zig`) |

## Заміри

Ryzen 7 9700X, RX 6800 XT, Windows 11, грудень 2026, медіани 5 прогонів (`scripts/bench-win.ps1`, 64 КіБ потоки з `CSI 6n` DSR-бар'єром, `dsr_ok = 5/5`):

| Конфігурація | Запуск `cmd` / `ps5` | `plain` 6 МіБ (DSR) | `sgr` 3,1 МіБ (DSR) | `short` 1 МіБ (DSR) |
|---|---:|---:|---:|---:|
| **`zterm` OpenGL + OpenConsole 1.25** | **231,4 / 340,8 мс** | **23,0 мс (262,3 МіБ/с)** | **27,5 мс (113,4 МіБ/с)** | **41,0 мс (25,1 МіБ/с)** |
| `zterm` Vulkan + OpenConsole 1.25 | 262,3 / 373,1 мс | 22,9 мс (263,2 МіБ/с) | 27,8 мс (112,4 МіБ/с) | 40,1 мс (25,8 МіБ/с) |
| `zterm` OpenGL + inbox ConHost | 231,4 / 341,7 мс | 246,3 мс (24,5 МіБ/с) | 188,8 мс (16,5 МіБ/с) | 1044,9 мс (1,0 МіБ/с) |

Свіжий OpenConsole `1.25.2612.18001` прискорює потік у **10,7×** на `plain`, **6,9×** на `sgr` і **25,5×** на коротких рядках `short` порівняно зі стандартним ConHost Windows 11 (історичний замір D3D11 + inbox ConHost: 284 мс / 263 мс, Alacritty 0.17.0: 410 мс / 299 мс).

Windows soak-тест (`scripts/soak-win.ps1`, 16 с, потік 24-bit SGR + кирилиця + ZWJ-емодзі + лігатури + `OSC 8/133/9;4`, циклічні IPC `split`/`close-pane`/`set-theme`/`reload-config`):
- **OpenGL**: `exit=0`, `WS 83,46 -> 105,77 MiB`, `Handles 326 -> 319 (−7)`, `GDI 18 -> 18 (0)`, `USER 20 -> 20 (0)`.
- **Vulkan (+ `VK_LAYER_KHRONOS_validation`)**: `exit=0`, `0` помилок валідації, `WS 96,07 -> 104,94 MiB`, `Handles 356 -> 349 (−7)`, `GDI 16 -> 16 (0)`, `USER 17 -> 16 (−1)`.

Windows `ReleaseSafe` (`-Doptimize=safe`) chaos-стрес (256 КіБ `os.urandom`, 69 КіБ ворожих VT/SGR/Kitty/Sixel послідовностей, 1 МіБ рядок без `\n`, 5000 комбінуючих знаків, 256 КіБ OSC/DCS/APC + ST, далі 8 с потоку SGR/CJK/ZWJ/Kitty/Sixel + швидкий екстремальний resize `80×60`..`1400×900` + конкурентний IPC-шторм):
- **OpenGL**: `exit=0`, `DSR_OK` (до й після), `37` ресайзів, `IPC 28/28`, `stderr = 0 байт`, `Peak WS 163,8 MiB`.
- **Vulkan (+ `VK_LAYER_KHRONOS_validation` instance+device)**: `exit=0`, `0` помилок валідації (`VUID`), `DSR_OK` (до й після), `32` ресайзи, `IPC 29/29`, `Handles 342 -> 320`, `GDI 16 -> 16`, `USER 16 -> 16`, `Peak WS 190,6 MiB`.

Візуальний паритет Windows `OpenGL` vs `Vulkan` (`800×528`, `Consolas 14pt`, `padding=0`, TrueColor-смуги, 5 стилів підкреслення, bold/italic/strike/inverse/overline/dim, лігатури, кирилиця+CJK, color/ZWJ-емодзі, boxdraw/Powerline, Kitty RGBA/PNG/crop + Sixel, split dimming + Command Palette):
- **Scene 1 (Golden Main)**: `0 / 416 000` піксельних розбіжностей усередині вікна (`y=0..519`), `mean_abs_diff = 0,001/255`, `p99 = 0`, `>16: 0,003%` (лише 11 пікселів заокруглених нижніх кутів Windows 11).
- **Scene 2 (Split Dimming + Command Palette)**: `0 / 416 000` розбіжностей усередині (`y=0..519`), `mean_abs_diff = 0,001/255`, `p99 = 0`, `>16: 0,002%` (10 пікселів кутів). TrueColor `(255,48,48)` / `(48,255,48)` / `(48,112,255)` і всі 4 графічні області збіглися попіксельно (`13 420` не-фонових пікселів на обох бекендах).

Linux (headless `cage`, i7-8550U, грудень 2026): `zterm` випередив `foot 1.28.0 +pgo` на всіх 7 end-to-end тестах 16 МіБ (`ascii` 35.4 vs 24.9, `sgr` 53.7 vs 36.1, `cyrillic` 43.2 vs 18.1, `cjk` 24.9 vs 17.6, `cursor` 77.2 vs 70.2, `scroll_region` 22.7 vs 18.1 МіБ/с).

Профілювання коротких рядків `short` (`y\r\n`, 16 МіБ, масштаб 125%, медіана 3 прогонів у headless `cage`, `scripts/bench-vs-foot.sh --mb=16 --runs=3 --scale=1.25 --payload=short`):

| Термінал / варіант | Пропускна здатність | CPU термінала (`user / sys / tot`) | Разом із `feeder` |
|---|---:|---:|---:|
| `zterm` до оптимізації | 10,95 МіБ/с | `1,12 / 1,22 / 2,34 с` | `3,47 с` |
| `zterm` після оптимізації | 10,80 МіБ/с | `0,48 / 0,70 / 1,15 с` (**−51%**) | `2,65 с` (**−24%**) |
| `foot 1.28.0 +pgo` | 11,27 МіБ/с | `1,49 / 0,27 / 1,75 с` | `3,14 с` |

`zterm` споживає на **34% менше** CPU термінала (`1,15 с` vs `1,75 с`) і на **16% менше** сумарного CPU (`2,65 с` vs `3,14 с`), ніж `foot`. Стеля ядра Linux `N_TTY` `ONLCR` (`zterm-ptybench drain`: `14,6 МіБ/с` після розширення `\n -> \r\n` = `10,9 МіБ/с` до розширення; `core`: `14,2 МіБ/с` = `10,6 МіБ/с`), тому обидва термінали на `short` упираються в `n_tty_write` ядра.

Затримка від клавіші до кадру (Linux headless `cage`, `scripts/bench-latency.sh --samples=40`): `min = 704 us`, `p50 = 791 us`, `p95 = 893 us`, `p99 = 1847 us`, `max = 14686 us` (покращено з `p50 = 1062 us`, `p95 = 1236 us`).

Час запуску оболонки та першого кадру (Linux headless `cage`, `scripts/bench-startup.sh --runs=7`, медіана 7 прогонів):

| Режим | `child_start` до | `child_start` після | `first_frame` до | `first_frame` після |
|---|---:|---:|---:|---:|
| `zterm` standalone (теплий кеш) | 19,26 мс | **3,05 мс** (−84%) | 21,07 мс | **5,44 мс** (−74%) |
| `zterm` standalone (холодний кеш) | 19,13 мс | **3,05 мс** (−84%) | 21,05 мс | **15,39 мс** (−27%) |
| `zterm --client` (теплий сервер) | 3,01 мс | **2,78 мс** (−8%) | 4,82 мс | **4,55 мс** (−6%) |
| `zterm-client` (статичний, без libc) | — | **1,48 мс** (min 1,34) | — | **3,08 мс** (min 2,88) |
| `foot 1.28.0 +pgo` standalone | 20,36 мс | 20,18 мс | n/a | n/a |
| `footclient` (теплий сервер) | 1,64 мс | 1,64 мс | n/a | n/a |

Порівняння енергоспоживання SHM vs GPU (EGL/GLES2) на ноутбуці (`Intel Core i7-8550U`, `Mesa Intel UHD Graphics 620 / iris`, headless `cage` `WLR_RENDERER=gles2`, AC / `BAT0=Full`, Intel RAPL, `scripts/bench-power.sh --runs=3 --duration=5`, черговані прогони `ABABAB`):

| Сценарій | Бекенд | `pkg` | `core` | `igpu` | `dram` | `psys` | `zterm` CPU | `cage` CPU | `vcsw/s` | RSS |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `idle` | `shm` | 2,81 Вт | 1,54 Вт | 0,02 Вт | 0,35 Вт | 12,75 Вт | 0,0% | 0,0% | 0 | 15,2 МіБ |
| `idle` | `gpu` | 2,14 Вт | 1,03 Вт | 0,00 Вт | 0,29 Вт | 11,64 Вт | 0,0% | 0,0% | 0 | 65,6 МіБ |
| `idle_blink` | `shm` | 2,09 Вт | 0,98 Вт | 0,00 Вт | 0,29 Вт | 11,56 Вт | 0,0% | 0,2% | 4 | 15,1 МіБ |
| `idle_blink` | `gpu` | 1,96 Вт | 0,85 Вт | 0,00 Вт | 0,29 Вт | 11,48 Вт | 0,0% | 0,0% | 4 | 65,5 МіБ |
| `typing` | `shm` | 2,20 Вт | 1,04 Вт | 0,01 Вт | 0,30 Вт | 11,76 Вт | 0,0% | 0,4% | 40 | 14,4 МіБ |
| `typing` | `gpu` | 1,99 Вт | 0,84 Вт | 0,01 Вт | 0,29 Вт | 11,48 Вт | 0,4% | 0,2% | 40 | 64,9 МіБ |
| `scroll_60hz` | `shm` | 4,24 Вт | 2,84 Вт | 0,09 Вт | 0,60 Вт | 14,96 Вт | 6,2% | 2,8% | 234 | 16,3 МіБ |
| `scroll_60hz` | `gpu` | **3,04 Вт** | **1,76 Вт** | 0,09 Вт | **0,34 Вт** | **13,75 Вт** | **1,8%** | **0,6%** | 234 | 66,9 МіБ |
| `scroll_fast` | `shm` | 4,81 Вт | 3,40 Вт | 0,09 Вт | 0,54 Вт | 16,11 Вт | 7,0% | 3,4% | 402 | 16,2 МіБ |
| `scroll_fast` | `gpu` | **3,40 Вт** | **2,11 Вт** | 0,09 Вт | **0,32 Вт** | **14,45 Вт** | **1,8%** | **0,6%** | 414 | 66,9 МіБ |

Оптимізації `EglGpu` (`wl_surface_frame` vsync-pacing перед `eglSwapBuffers`, `makeCurrentIfNeeded`, пропуск незмінених кадрів через `computeFrameHash`) усунули зайві перемальовування й знизили навантаження на `scroll_fast` (до: `5,7%` CPU термінала, `939 vcsw/s`, `0,19 Вт` iGPU; після на унікальних рядках: `1,8%` CPU, `414 vcsw/s`, `0,09 Вт` iGPU; на однакових рядках кадри пропускаються повністю). Висновок: у спокої й під час набору тексту обидва бекенди майже рівні (`shm` використовує в **4,3 раза менше** RSS — `~15 МіБ` vs `~66 МіБ`), а при активному прокручуванні `gpu` економить **1,2–1,4 Вт `pkg`** (**−28%..−29%**) і в **3,4–3,9 раза менше CPU**.

Автоматизований набір регресійних бенчмарків (`scripts/bench-regression.sh`, 24 метрики в `bench-results/baseline.json`, історія повторних запусків з параметрами середовища в `bench-results/history.jsonl`):

| Категорія | Ключові базові значення (медіана 3 прогонів) |
|---|---|
| Ядро (`core.*`) | `ascii` 409, `short` 111, `sgr` 259, `cyrillic` 227, `cjk` 232, `cursor` 276, `scroll_region` 265 МіБ/с |
| End-to-end (`e2e.*`, 8 МіБ) | `ascii` 77,52 МіБ/с, `short` 11,26 МіБ/с (`0,57 с` CPU) |
| Затримка (`latency.*`) | `p50` 1081 us, `p95` 1298 us |
| Запуск (`startup.*`) | standalone теплий `3,20 мс` / `5,40 мс`, холодний `3,11 мс` / `15,38 мс`, `zterm-client` `1,49 мс` / `3,08 мс` |
| Пікова пам'ять (`memory.*`, `VmHWM`) | `idle_shm` 15,83 МіБ, `idle_gpu` 64,03 МіБ, `scrollback` 29,57 МіБ, `server_5win` 35,71 МіБ |

Прискорений soak-стрес (`scripts/soak-test.sh --duration=180s --sample-interval=5s --log-rate-lps=2000`, `zterm --server` під headless `cage` pixman):
- Обсяг: `181,1 с`, ~`362 200` унікальних рядків (`24-bit SGR` + кирилиця + унікальні `OSC 8` + `OSC 133`/`OSC 0`), `36` циклів відкриття/закриття split/tab/client-вікон та `36` атомарних релоадів конфігу (зокрема `7` зламаних TOML).
- Пам'ять: RSS `30,17 -> 30,95 МіБ` (delta `+0,78 МіБ`, після `t=100 с` вихід на плато `30,90 -> 30,95 МіБ`), піковий `HWM = 39,67 МіБ`.
- Файлові дескриптори й зомбі: `FDs 18 -> 18` (`delta = +0,0`, `max = 18`), `zombies = 0`.
- Затримка: `p50 892 -> 790 us`, `p95 late = 9620 us`, `max = 16223 us` — **`Verdict: PASS`**.

Багатогодинний 2-годинний soak-тест (`scripts/soak-test.sh --duration=2h --sample-interval=30s --log-rate-lps=300`, `zterm --server` під headless `cage` pixman):
- Обсяг: `7202,1 с` (`2 год`), `240` семплів (`180` steady-state), ~`2 160 630` унікальних рядків (`300 lps`, `24-bit SGR` + кирилиця + унікальні `OSC 8` + `OSC 133`/`OSC 0`), `240` циклів відкриття/закриття split і tab, `120` циклів тимчасових клієнтських вікон та `240` атомарних релоадів конфігу (зокрема `48` зламаних TOML).
- Пам'ять (steady-state): RSS `31,79 -> 33,41 МіБ` (`delta = +1,63 МіБ`, нахил `+1,09 МіБ/год`, `max = 33,43 МіБ`, піковий `HWM = 41,79 МіБ`, фінальний `PSS = 29,76 МіБ`).
- Файлові дескриптори й зомбі: `FDs 18 -> 18` (`delta = +0,0`, `max = 18`, `threads = 2`), `zombies = 0`, `alive = 1` на всіх `240` семплах.
- Затримка: `p50 1257 -> 1214 us` (без деградації), `p95 late = 7632 us`, `max = 16402 us` — **`Verdict: PASS`**.
