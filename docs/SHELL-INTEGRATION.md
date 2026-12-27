# Shell Integration

Shell integration — це невеликі скрипти для вашої оболонки, які повідомляють `zterm`, **де починається промпт, де команда і де її вивід**, а також **у якій теці ви зараз**. Без них `zterm` бачить лише потік символів; з ними — розуміє структуру сесії.

Скрипти лежать у [`extra/shell-integration/`](../extra/shell-integration) і входять у кожен релізний архів:

| Файл | Оболонка |
|---|---|
| `zterm.ps1` | Windows PowerShell 5.1 і PowerShell 7+ (`pwsh`) |
| `zterm.bash` | Bash 4+ |
| `zterm.zsh` + `zsh/.zshrc` | Zsh (через тимчасовий `ZDOTDIR`) |
| `zterm.fish` | Fish 3+ |

> [!NOTE]
> Для `cmd.exe` інтеграції немає: у нього немає хуків до/після команди. Використовуйте PowerShell.

---

## Зміст

1. [Що це дає](#1-що-це-дає)
2. [Швидкий старт (рекомендовано)](#2-швидкий-старт-рекомендовано)
3. [Windows: PowerShell](#3-windows-powershell)
4. [Linux: Bash, Zsh, Fish](#4-linux-bash-zsh-fish)
5. [Де zterm шукає скрипти](#5-де-zterm-шукає-скрипти)
6. [Гарячі клавіші та налаштування](#6-гарячі-клавіші-та-налаштування)
7. [Сумісність із Oh My Posh, Starship, Powerlevel10k](#7-сумісність-із-oh-my-posh-starship-powerlevel10k)
8. [Як це працює всередині (OSC 133 / OSC 7)](#8-як-це-працює-всередині-osc-133--osc-7)
9. [Інтеграція у власний промпт](#9-інтеграція-у-власний-промпт)
10. [Діагностика](#10-діагностика)

---

## 1. Що це дає

| Можливість | Як користуватися | Без інтеграції |
|---|---|---|
| **Стрибки між командами** | `Ctrl+Shift+Z` — попередній промпт, `Ctrl+Shift+X` — наступний | лише прокрутка |
| **Копіювання виводу останньої команди** | `Ctrl+Shift+Y` | виділяти мишею |
| **Вивід останньої команди в пейджері/редакторі** | `Ctrl+Shift+G` | — |
| **Нова вкладка/спліт у поточній теці** | `Ctrl+Shift+T`, `Ctrl+Shift+D`, `Ctrl+Shift+R` | відкривається домашня тека |
| **Сповіщення про довгі команди** | команда > `long_command_sec` (10 с), вікно не у фокусі | — |
| **Код завершення команди** | передається у `zterm` (`OSC 133;D;<code>`) | — |

![Shell integration, IPC та прогрес](media/ipc-shell-progress.gif)

---

## 2. Швидкий старт (рекомендовано)

1. Запустіть `zterm` один раз — він сам створить конфіг:
   - Windows: `%APPDATA%\zterm\zterm.toml`
   - Linux: `~/.config/zterm/zterm.toml`
2. Відкрийте конфіг (або `Ctrl+,` → вкладка **Modules**) і ввімкніть автоінжекцію:

   ```toml
   [modules.shell_integration]
   enabled = true       # за замовчуванням true
   auto_inject = true   # за замовчуванням false — увімкніть
   ```

3. Відкрийте нову вкладку (`Ctrl+Shift+T`) — готово. Перевірка:

   ```sh
   echo $ZTERM_SHELL_INTEGRATION          # bash/zsh/fish → 1
   ```

   ```powershell
   $env:ZTERM_SHELL_INTEGRATION           # PowerShell → 1
   ```

Автоінжекція **не змінює** ваші файли (`$PROFILE`, `.bashrc`, `.zshrc`, `config.fish`): `zterm` лише додає аргументи запуску оболонки, а ваші звичайні налаштування завантажуються як завжди.

> [!IMPORTANT]
> Автоінжекція спрацьовує, лише коли оболонка запускається **без додаткових аргументів** (наприклад, `pwsh.exe`, `bash`). Якщо у `[terminal.shell]` вказано `args`, або вкладка запущена з командою (`zterm -e ...`), підключіть скрипт вручну (див. нижче).

---

## 3. Windows: PowerShell

### 3.1. Автоматично

З `auto_inject = true` `zterm` запускає PowerShell так:

```text
pwsh.exe -NoExit -ExecutionPolicy Bypass -Command "try { . $env:ZTERM_SHELL_INTEGRATION_SCRIPT } catch {}"
```

- Спочатку, як завжди, завантажується ваш `$PROFILE` (Oh My Posh, аліаси, модулі).
- Потім підключається `zterm.ps1`, який **обгортає** вже налаштований `prompt` — тож ваш вигляд промпту не змінюється.
- `-ExecutionPolicy Bypass` діє лише для цього процесу і не змінює системну політику.

Працює для `powershell.exe` (5.1) і `pwsh.exe` (7+). Яку оболонку обирає `zterm`: `ZTERM_SHELL` → `[terminal.shell]` → `pwsh.exe` → `powershell.exe`.

### 3.2. Вручну через `$PROFILE`

Якщо ви не хочете автоінжекцію або запускаєте PowerShell з аргументами, додайте в **кінець** свого профілю:

```powershell
# Відкрити профіль у блокноті (створить файл, якщо його немає)
if (-not (Test-Path $PROFILE)) { New-Item -ItemType File -Force $PROFILE | Out-Null }
notepad $PROFILE
```

```powershell
# --- zterm shell integration (в самому кінці $PROFILE) ---
if ($env:TERM_PROGRAM -eq 'zterm') {
    . 'C:\Tools\zterm\shell-integration\zterm.ps1'
}
```

`zterm` завжди виставляє `TERM_PROGRAM=zterm`, тому в інших терміналах (Windows Terminal, VS Code) скрипт не підключиться. Подвійне підключення (вручну + автоматично) безпечне — скрипт має захист `$global:__ZtermShellIntegrationLoaded`.

> [!TIP]
> Якщо отримуєте помилку «running scripts is disabled on this system», дозвольте локальні скрипти для свого користувача:
> ```powershell
> Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
> ```

### 3.3. Як розкласти файли з релізного архіву

```text
C:\Tools\zterm\
├── zterm.exe
├── zterm-client.exe
├── OpenConsole.exe
├── conpty.dll
├── shell-integration\
│   ├── zterm.ps1      ← zterm знаходить цю теку поруч із zterm.exe автоматично
│   ├── zterm.bash
│   ├── zterm.zsh
│   └── zterm.fish
└── docs\ ...
```

Якщо ви тримаєте скрипти деінде, вкажіть теку ресурсів:

```powershell
[Environment]::SetEnvironmentVariable('ZTERM_RESOURCES_DIR', 'D:\dotfiles\zterm', 'User')
# zterm шукатиме D:\dotfiles\zterm\shell-integration\zterm.ps1
```

або скопіюйте `shell-integration` у `%APPDATA%\zterm\shell-integration\`.

---

## 4. Linux: Bash, Zsh, Fish

### 4.1. Встановлення скриптів

| Спосіб встановлення | Куди потрапляють скрипти |
|---|---|
| AUR (`zterm-git`) | `/usr/share/zterm/shell-integration/` |
| Архів + `./install.sh` (за замовчуванням `PREFIX=~/.local`) | `~/.local/share/zterm/shell-integration/` |
| Архів + `PREFIX=/usr/local ./install.sh` | `/usr/local/share/zterm/shell-integration/` |
| Збірка з вихідників (`zig build`) | `extra/shell-integration/` поруч із репозиторієм — знаходиться автоматично |

### 4.2. Автоматично

З `auto_inject = true` `zterm` запускає оболонку так:

| Оболонка | Що робить `zterm` | Ваші файли |
|---|---|---|
| **bash** | `bash --init-file …/zterm.bash` | скрипт сам підвантажує `/etc/bash.bashrc` і `~/.bashrc` (або `~/.bash_profile`) |
| **zsh** | тимчасово ставить `ZDOTDIR=…/shell-integration/zsh` | спеціальний `.zshrc` відновлює ваш `ZDOTDIR`, завантажує ваш `~/.zshrc`, потім `zterm.zsh` |
| **fish** | `fish --init-command "source …/zterm.fish"` | `config.fish` завантажується як завжди |

### 4.3. Вручну

Bash — у кінець `~/.bashrc`:

```bash
if [[ "$TERM_PROGRAM" == "zterm" ]]; then
    source ~/.local/share/zterm/shell-integration/zterm.bash
fi
```

Zsh — у кінець `~/.zshrc` (після Oh My Zsh / Powerlevel10k):

```zsh
if [[ "$TERM_PROGRAM" == "zterm" ]]; then
    source ~/.local/share/zterm/shell-integration/zterm.zsh
fi
```

Fish — у `~/.config/fish/config.fish`:

```fish
if test "$TERM_PROGRAM" = zterm
    source ~/.local/share/zterm/shell-integration/zterm.fish
end
```

Для AUR замініть шлях на `/usr/share/zterm/shell-integration/…`.

### 4.4. Через SSH

Скрипти працюють і на віддаленій машині: скопіюйте потрібний файл і підключіть його там так само. `TERM_PROGRAM` через SSH зазвичай не передається, тож умову можна прибрати або передати змінну явно (`SendEnv TERM_PROGRAM` у `~/.ssh/config` + `AcceptEnv` на сервері).

---

## 5. Де zterm шукає скрипти

**Windows** (перевіряється наявність `zterm.ps1`):

1. `%ZTERM_RESOURCES_DIR%\shell-integration\`
2. `<тека zterm.exe>\shell-integration\` ← релізний архів
3. `<тека zterm.exe>\..\..\extra\shell-integration\` ← `zig-out\bin` у репозиторії
4. `%APPDATA%\zterm\shell-integration\`

**Linux** (перевіряється наявність `zterm.bash`):

1. `$ZTERM_RESOURCES_DIR/shell-integration/`
2. `/usr/share/zterm/shell-integration/`
3. `/usr/local/share/zterm/shell-integration/`
4. `~/.local/share/zterm/shell-integration/`
5. `<тека zterm>/../../extra/shell-integration/` ← `zig-out/bin` у репозиторії

Змінні середовища, які `zterm` виставляє в кожній панелі:

| Змінна | Значення |
|---|---|
| `TERM_PROGRAM` | `zterm` |
| `TERM` / `COLORTERM` | `xterm-256color` (або `terminal.term`) / `truecolor` |
| `ZTERM_LISTEN_SOCKET` | сокет/pipe цього екземпляра для `zterm msg` |
| `ZTERM_SHELL_INTEGRATION` | `1`, якщо скрипт було автоматично підключено |
| `ZTERM_SHELL_INTEGRATION_SCRIPT` | повний шлях до підключеного скрипта (PowerShell, zsh) |

---

## 6. Гарячі клавіші та налаштування

| Клавіші | Дія | Дія в `[keyboard.bindings]` |
|---|---|---|
| `Ctrl+Shift+Z` | до попереднього промпту | `ScrollPrevPrompt` |
| `Ctrl+Shift+X` | до наступного промпту | `ScrollNextPrompt` |
| `Ctrl+Shift+Y` | скопіювати вивід останньої команди | `CopyLastOutput` |
| `Ctrl+Shift+G` | відкрити вивід останньої команди в пейджері | `PipeLastOutput` |
| `Ctrl+Shift+E` | відкрити всю історію в пейджері | `PipeScrollback` |

Повний список параметрів модуля:

```toml
[modules.shell_integration]
enabled = true            # обробляти OSC 133 / OSC 7
prompt_jumps = true       # Ctrl+Shift+Z / Ctrl+Shift+X
copy_last_output = true   # Ctrl+Shift+Y
auto_inject = true        # автоматично підключати скрипти
# Команда для Ctrl+Shift+G / Ctrl+Shift+E. Порожньо = за замовчуванням:
#   Linux:   ${VISUAL:-${EDITOR:-${PAGER:-less}}}
#   Windows: more
pipe_pager = ""
# Приклади:
# pipe_pager = "nvim -R"          # Linux / Windows
# pipe_pager = "code --wait"      # VS Code
# pipe_pager = "notepad"          # Windows

[modules.notifications]
long_command_sec = 10     # сповіщати про команди, довші за N секунд (0 = вимкнути)
only_unfocused = true     # лише коли вікно/панель не у фокусі
```

Перепризначення клавіш, наприклад на `Alt+↑` / `Alt+↓`:

```toml
[[keyboard.bindings]]
key = "Up"
mods = "Alt"
action = "ScrollPrevPrompt"

[[keyboard.bindings]]
key = "Down"
mods = "Alt"
action = "ScrollNextPrompt"
```

---

## 7. Сумісність із Oh My Posh, Starship, Powerlevel10k

Скрипти **обгортають** ваш наявний промпт, а не замінюють його.

- **PowerShell + Oh My Posh / Starship.** Автоінжекція підключає `zterm.ps1` *після* `$PROFILE`, тож усе працює одразу. Якщо підключаєте вручну — рядок із `zterm.ps1` має стояти **після** `oh-my-posh init …` / `Invoke-Expression (&starship init powershell)`.
- **PSReadLine.** `zterm.ps1` перехоплює `Enter`, щоб позначити початок команди (`OSC 133;C`). Якщо у вас власний обробник `Enter`, підключіть `zterm.ps1` перед ним і викличте в ньому `[Console]::Write("$([char]27)]133;C$([char]7)")` перед `AcceptLine()`.
- **Zsh + Oh My Zsh / Powerlevel10k.** Підключайте `zterm.zsh` в самому кінці `~/.zshrc`. Хуки додаються через `precmd`/`preexec` і не конфліктують з іншими.
- **Bash + bash-preexec (Atuin, Starship тощо).** `zterm.bash` ставить власну пастку `trap … DEBUG`, яка замінить пастку `bash-preexec`. У цьому разі не підключайте `zterm.bash`, а додайте хуки через `bash-preexec` (після його підключення в `~/.bashrc`):

  ```bash
  if [[ "$TERM_PROGRAM" == "zterm" ]]; then
      __zt_preexec() { printf '\e]133;C\a'; }
      __zt_precmd()  { printf '\e]133;D;%s\a\e]7;file://%s%s\a\e]133;A\a' "$?" "$HOSTNAME" "$PWD"; }
      preexec_functions+=(__zt_preexec)
      precmd_functions+=(__zt_precmd)
      PS1="${PS1}"'\[\e]133;B\a\]'
  fi
  ```

---

## 8. Як це працює всередині (OSC 133 / OSC 7)

Оболонка друкує невидимі керувальні послідовності:

| Послідовність | Коли | Значення |
|---|---|---|
| `ESC ] 133 ; A BEL` | перед промптом | початок промпту |
| `ESC ] 133 ; B BEL` | після промпту | початок вводу команди |
| `ESC ] 133 ; C BEL` | після `Enter` | початок виводу команди |
| `ESC ] 133 ; D ; <код> BEL` | перед наступним промптом | кінець команди та її код завершення |
| `ESC ] 7 ; file://<host>/<шлях> BEL` | перед кожним промптом | поточна тека (URL-кодована) |

Приклад одного циклу «промпт → команда → вивід» (`⟨…⟩` — невидимі послідовності):

```text
⟨OSC 7;file://pc/C:/Users/me/Projects⟩⟨OSC 133;A⟩PS C:\Users\me\Projects> ⟨OSC 133;B⟩git status
⟨OSC 133;C⟩On branch main
nothing to commit, working tree clean
⟨OSC 133;D;0⟩⟨OSC 7;…⟩⟨OSC 133;A⟩PS C:\Users\me\Projects> ⟨OSC 133;B⟩
```

На Windows шлях в `OSC 7` має вигляд `file://HOST/C:/Users/me` — `zterm` декодує його в `C:\Users\me`.

---

## 9. Інтеграція у власний промпт

Якщо ви не хочете використовувати готові скрипти, достатньо друкувати послідовності самостійно.

Мінімальний Bash:

```bash
PS1='\[\e]133;A\a\]\u@\h:\w\$ \[\e]133;B\a\]'
PROMPT_COMMAND='printf "\e]133;D;%s\a\e]7;file://%s%s\a" "$?" "$HOSTNAME" "$PWD"'
```

Мінімальний PowerShell:

```powershell
function prompt {
    $e = [char]27; $b = [char]7
    $cwd = $PWD.ProviderPath -replace '\\', '/'
    "$e]7;file://$env:COMPUTERNAME/$cwd$b$e]133;A${b}PS $PWD> $e]133;B$b"
}
```

Стрибки між промптами запрацюють уже з `A`/`B`; для `Ctrl+Shift+Y`/`Ctrl+Shift+G` і сповіщень потрібні ще `C` і `D`.

---

## 10. Діагностика

| Симптом | Причина та рішення |
|---|---|
| `$env:ZTERM_SHELL_INTEGRATION` порожня | `auto_inject` вимкнено, оболонка запущена з аргументами або скрипти не знайдено (див. [розділ 5](#5-де-zterm-шукає-скрипти)). Перевірте конфіг командою `zterm --check-config`, а наявність файлу — `Test-Path <тека zterm.exe>\shell-integration\zterm.ps1`. |
| `Ctrl+Shift+Z` нічого не робить | У поточній історії ще немає жодної мітки `OSC 133;A` — виконайте кілька команд після підключення скрипта. Також перевірте `prompt_jumps = true`. |
| Нова вкладка відкривається не в поточній теці | Оболонка не надсилає `OSC 7`. Для PowerShell — лише теки файлової системи (не `HKLM:\`, `Env:\`). |
| `Ctrl+Shift+Y` копіює порожній рядок | Немає мітки `OSC 133;C` (у PowerShell — інший модуль перехопив `Enter`, див. [розділ 7](#7-сумісність-із-oh-my-posh-starship-powerlevel10k)). |
| «running scripts is disabled» у PowerShell | `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` (лише для ручного підключення; автоінжекція використовує `-ExecutionPolicy Bypass`). |
| Немає сповіщень про довгі команди | Сповіщення приходять лише коли вікно не у фокусі (`only_unfocused = true`) і команда довша за `long_command_sec`. |

Подивитися, що саме надсилає оболонка, можна так (Linux):

```bash
script -q -c 'bash -i' /dev/null | cat -v | grep -o '\^\[\]133;[A-D][^^]*'
```

---

Див. також: [INSTALL.md](INSTALL.md) · [README](../README.uk.md) · [CONFIG.md](CONFIG.md) · [FEATURES.md](FEATURES.md)
