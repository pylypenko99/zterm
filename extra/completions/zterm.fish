# Fish completions for zterm

set -l zterm_modules links hints search vi_mode command_palette mux shell_integration notifications paste_guard graphics boxdraw ligatures color_emoji primary_selection fractional_scale ime appearance theme ipc font_cache renderer kitty_keyboard
set -l zterm_msg_cmds ls new-window reload-config notify new-tab split close-pane set-theme set-font-size set-opacity send-text get-text latency save-session restore-session modules module

function __zterm_using_init_config
    set -l cmd (commandline -opc)
    set -q cmd[2]; and test "$cmd[2]" = "init-config"
end

function __zterm_using_msg
    set -l cmd (commandline -opc)
    set -q cmd[2]; and test "$cmd[2]" = "msg"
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
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -s h -l help -d 'Show help message and exit'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -s v -l version -d 'Print version and exit'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l init-config -r -F -d 'Generate full documented config file'
complete -c zterm -n 'not __zterm_using_msg' -l force -d 'Overwrite existing config with init-config'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l shell -r -d 'Default shell executable'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l opacity -r -d 'Background opacity (0.0..1.0)'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l opacity-cells -d 'Apply opacity to non-default cell backgrounds'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l blur -d 'Enable Wayland background blur'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l renderer -x -a 'shm gpu auto' -d 'Renderer backend'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l theme -x -a 'dark light' -d 'Initial color theme'
complete -c zterm -n 'not __zterm_using_msg' -l config -r -F -d 'Path to config file'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -s W -l window-size-chars -x -d 'Initial size (COLSxLINES)'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l history -x -d 'Scrollback history lines'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l latency-log -d 'Log key-to-screen latency samples'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l restore-session -r -F -d 'Restore session from file'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l session -r -F -d 'Override session file path'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l server -d 'Run as background daemon'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -l client -d 'Open a new window via running server'
complete -c zterm -n 'not __zterm_using_msg; and not __zterm_using_init_config' -s e -d 'Execute command'

# init-config subcommand
complete -c zterm -n 'not __zterm_using_msg; and test (count (commandline -opc)) -eq 1' -f -a 'init-config' -d 'Generate full documented config file'
complete -c zterm -n '__zterm_using_init_config' -s h -l help -d 'Show help message and exit'
complete -c zterm -n '__zterm_using_init_config' -s f -l force -d 'Overwrite existing config file'

# msg subcommand
complete -c zterm -n 'not __zterm_using_msg; and test (count (commandline -opc)) -eq 1' -f -a 'msg' -d 'Send IPC command to zterm'
complete -c zterm -n '__zterm_using_msg' -f -l socket -r -d 'Custom IPC socket path'

complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'ls' -d 'List windows and panes'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'new-window' -d 'Open a new window'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'reload-config' -d 'Reload configuration'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'notify' -d 'Send a desktop notification'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'new-tab' -d 'Open a new tab'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'split' -d 'Split current pane'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'close-pane' -d 'Close active pane'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'set-theme' -d 'Switch color theme'
complete -c zterm -n '__zterm_needs_msg_subcmd' -f -a 'set-font-size' -d 'Set font size'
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
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = set-theme; and test (__zterm_msg_pos_count) -eq 1' -f -a 'dark light'
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = module; and test (__zterm_msg_pos_count) -eq 1' -f -a "$zterm_modules"
complete -c zterm -n '__zterm_using_msg; and test (__zterm_msg_subcmd) = module; and test (__zterm_msg_pos_count) -eq 2' -f -a 'on off toggle'
