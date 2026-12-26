# Fish completions for zterm

set -l zterm_modules links hints search vi_mode command_palette mux scrollbar shell_integration notifications paste_guard graphics boxdraw ligatures color_emoji primary_selection fractional_scale ime appearance theme ipc font_cache renderer kitty_keyboard
set -l zterm_themes dark light auto zterm-dark zterm-light foot catppuccin-mocha catppuccin-latte gruvbox-dark nord tokyo-night dracula solarized-light

function __zterm_subcmd
    set -l cmd (commandline -opc)
    if set -q cmd[2]
        echo $cmd[2]
    end
end

function __zterm_using_top
    set -l sc (__zterm_subcmd)
    not contains -- "$sc" init-config settings theme msg
end

function __zterm_using_msg
    test (__zterm_subcmd) = "msg"
end

function __zterm_msg_subcmd
    set -l cmd (commandline -opc)
    set -l i 3
    while test $i -le (count $cmd)
        if string match -q -- '--socket=*' $cmd[$i]
            set i (math $i + 1)
            continue
        end
        echo $cmd[$i]
        return 0
    end
    return 1
end

function __zterm_needs_msg_subcmd
    __zterm_using_msg; and not __zterm_msg_subcmd >/dev/null
end

function __zterm_msg_pos_count
    set -l cmd (commandline -opc)
    set -l c 0
    set -l i 3
    while test $i -le (count $cmd)
        if string match -q -- '--socket=*' $cmd[$i]
            set i (math $i + 1)
            continue
        end
        set c (math $c + 1)
        set i (math $i + 1)
    end
    echo $c
end

# Top-level options
complete -c zterm -n __zterm_using_top -s h -l help -d 'Show help message and exit'
complete -c zterm -n __zterm_using_top -s v -l version -d 'Print version and exit'
complete -c zterm -n __zterm_using_top -l init-config -r -F -d 'Generate full documented config file'
complete -c zterm -n 'test (__zterm_subcmd) = init-config; or __zterm_using_top' -s f -l force -d 'Overwrite existing config with init-config'
complete -c zterm -n __zterm_using_top -l check-config -r -F -d 'Validate config and imports, then exit'
complete -c zterm -n __zterm_using_top -l config-editor -d 'Open graphical config editor on launch'
complete -c zterm -n __zterm_using_top -l shell -r -d 'Default shell executable'
complete -c zterm -n __zterm_using_top -s d -l working-directory -r -a '(__fish_complete_directories)' -d 'Initial working directory'
complete -c zterm -n __zterm_using_top -l opacity -r -d 'Background opacity (0.0..1.0)'
complete -c zterm -n __zterm_using_top -l opacity-cells -d 'Apply opacity to non-default cell backgrounds'
complete -c zterm -n __zterm_using_top -l blur -d 'Enable Wayland background blur'
complete -c zterm -n __zterm_using_top -l renderer -x -a 'opengl vulkan shm gpu auto' -d 'Renderer backend'
complete -c zterm -n __zterm_using_top -l theme -x -a 'dark light auto' -d 'Initial color theme'
complete -c zterm -n 'not __zterm_using_msg; and test (__zterm_subcmd) != theme' -l config -r -F -d 'Path to config file'
complete -c zterm -n __zterm_using_top -s W -l window-size-chars -x -d 'Initial size (COLSxLINES)'
complete -c zterm -n __zterm_using_top -l history -x -d 'Scrollback history lines'
complete -c zterm -n __zterm_using_top -l latency-log -d 'Log key-to-screen latency samples'
complete -c zterm -n __zterm_using_top -l restore-session -r -F -d 'Restore session from file'
complete -c zterm -n __zterm_using_top -l session -r -F -d 'Override session file path'
complete -c zterm -n __zterm_using_top -l server -d 'Run as background daemon'
complete -c zterm -n __zterm_using_top -l client -d 'Open a new window via running server'
complete -c zterm -n __zterm_using_top -l attach -r -d 'Attach to or create named persistent session'
complete -c zterm -n __zterm_using_top -l session-name -r -d 'Alias for --attach'
complete -c zterm -n __zterm_using_top -l profile -r -d 'Launch using named [profiles.NAME]'
complete -c zterm -n __zterm_using_top -l list-profiles -d 'List configured profiles and exit'
complete -c zterm -n __zterm_using_top -s e -d 'Execute command'

# Subcommands
complete -c zterm -n 'test (count (commandline -opc)) -eq 1' -f -a 'init-config' -d 'Generate full documented config file'
complete -c zterm -n 'test (count (commandline -opc)) -eq 1' -f -a 'settings' -d 'Open graphical config editor'
complete -c zterm -n 'test (count (commandline -opc)) -eq 1' -f -a 'theme' -d 'Manage installed themes'
complete -c zterm -n 'test (count (commandline -opc)) -eq 1' -f -a 'msg' -d 'Send IPC command to zterm'

# theme subcommand
complete -c zterm -n 'test (__zterm_subcmd) = theme; and test (count (commandline -opc)) -eq 2' -f -a 'list' -d 'List available themes'
complete -c zterm -n 'test (__zterm_subcmd) = theme; and test (count (commandline -opc)) -eq 2' -f -a 'install' -d 'Install theme from TOML file'
complete -c zterm -n 'test (__zterm_subcmd) = theme; and test (count (commandline -opc)) -eq 2' -f -a 'remove' -d 'Remove user-installed theme'

# msg subcommand
complete -c zterm -n '__zterm_using_msg' -f -l socket -r -d 'Custom IPC socket path'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'ping' -d 'Check if server is alive'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'quit shutdown' -d 'Stop running server'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'ls' -d 'List windows and panes'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'sessions ls-sessions' -d 'List detached/named sessions'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'detach' -d 'Detach active persistent session'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'attach' -d 'Attach to named session'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'kill-session' -d 'Kill named detached session'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'themes' -d 'List themes'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'install-theme' -d 'Install theme file'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'profiles' -d 'List configured profiles'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'new-window' -d 'Open a new window'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'reload-config' -d 'Reload configuration'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'notify' -d 'Send a desktop notification'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'new-tab' -d 'Open a new tab'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'split' -d 'Split current pane'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'resize-pane' -d 'Resize active pane'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'tabs' -d 'List tabs'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'rename-tab' -d 'Rename active tab'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'pin-tab' -d 'Pin/unpin active tab'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'move-tab' -d 'Move active tab'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'broadcast' -d 'Toggle broadcast input to all panes in tab'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'close-pane' -d 'Close active pane'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'set-theme' -d 'Switch color theme'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'config-editor' -d 'Control graphical config editor'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'set-font-size' -d 'Set font size'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'font-rendering' -d 'Inspect or change font rendering settings'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'set-opacity' -d 'Set window opacity'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'send-text' -d 'Send text to active pane'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'get-text' -d 'Get text from active pane'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'latency' -d 'Print key-to-screen latency stats'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'save-session' -d 'Save tabs, splits, and CWDs'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'restore-session' -d 'Restore saved session'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'modules' -d 'List status of all modules'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'module' -d 'Toggle or configure a module'

# msg argument completions
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = split; and test (__zterm_msg_pos_count) -eq 1' -f -a 'horizontal vertical'
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = resize-pane; and test (__zterm_msg_pos_count) -eq 1' -f -a 'left right up down'
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = move-tab; and test (__zterm_msg_pos_count) -eq 1' -f -a 'left right'
complete -c zterm -n '__zterm_using_msg; and contains -- (__zterm_msg_subcmd) pin-tab broadcast; and test (__zterm_msg_pos_count) -eq 1' -f -a 'on off toggle'
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = set-theme; and test (__zterm_msg_pos_count) -eq 1' -f -a "$zterm_themes"
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = config-editor; and test (__zterm_msg_pos_count) -eq 1' -f -a 'open close cancel revert validate save status set'
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = module; and test (__zterm_msg_pos_count) -eq 1' -f -a "$zterm_modules"
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = module; and test (__zterm_msg_pos_count) -eq 2' -f -a 'on off toggle'
