# Fish completions for zterm-client

set -l zterm_modules links hints search vi_mode command_palette mux scrollbar shell_integration notifications paste_guard graphics boxdraw ligatures color_emoji primary_selection fractional_scale ime appearance theme ipc font_cache renderer kitty_keyboard
set -l zterm_themes dark light auto zterm-dark zterm-light foot catppuccin-mocha catppuccin-latte gruvbox-dark nord tokyo-night dracula solarized-light

function __ztermc_using_msg
    set -l cmd (commandline -opc)
    set -q cmd[2]; and test "$cmd[2]" = "msg"
end

function __ztermc_msg_subcmd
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

function __ztermc_needs_msg_subcmd
    __ztermc_using_msg; and not __ztermc_msg_subcmd >/dev/null
end

function __ztermc_msg_pos_count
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

complete -c zterm-client -n 'not __ztermc_using_msg' -s h -l help -d 'Show help message and exit'
complete -c zterm-client -n 'not __ztermc_using_msg' -s v -l version -d 'Print version and exit'
complete -c zterm-client -n 'not __ztermc_using_msg' -s s -l socket -l server-socket -r -F -d 'Server Unix socket path'
complete -c zterm-client -n 'not __ztermc_using_msg' -l profile -r -d 'Launch using named [profiles.NAME]'
complete -c zterm-client -n 'not __ztermc_using_msg' -l attach -l session-name -r -d 'Attach to or create named persistent session'
complete -c zterm-client -n 'not __ztermc_using_msg' -s d -l working-directory -r -a '(__fish_complete_directories)' -d 'Initial working directory'
complete -c zterm-client -n 'not __ztermc_using_msg' -s e -d 'Execute command'

complete -c zterm-client -n 'not __ztermc_using_msg; and test (count (commandline -opc)) -eq 1' -f -a 'msg' -d 'Send IPC command to zterm'
complete -c zterm-client -n '__ztermc_using_msg' -f -l socket -r -d 'Custom IPC socket path'
complete -c zterm-client -n '__ztermc_needs_msg_subcmd' -f -a 'ls sessions ls-sessions detach attach kill-session themes install-theme profiles new-window reload-config notify new-tab split resize-pane tabs rename-tab pin-tab move-tab broadcast close-pane set-theme config-editor set-font-size font-rendering set-opacity send-text get-text latency save-session restore-session modules module'

complete -c zterm-client -n '__ztermc_using_msg; and test (__ztermc_msg_subcmd) = split; and test (__ztermc_msg_pos_count) -eq 1' -f -a 'horizontal vertical'
complete -c zterm-client -n '__ztermc_using_msg; and test (__ztermc_msg_subcmd) = resize-pane; and test (__ztermc_msg_pos_count) -eq 1' -f -a 'left right up down'
complete -c zterm-client -n '__ztermc_using_msg; and test (__ztermc_msg_subcmd) = move-tab; and test (__ztermc_msg_pos_count) -eq 1' -f -a 'left right'
complete -c zterm-client -n '__ztermc_using_msg; and contains -- (__ztermc_msg_subcmd) pin-tab broadcast; and test (__ztermc_msg_pos_count) -eq 1' -f -a 'on off toggle'
complete -c zterm-client -n '__ztermc_using_msg; and test (__ztermc_msg_subcmd) = set-theme; and test (__ztermc_msg_pos_count) -eq 1' -f -a "$zterm_themes"
complete -c zterm-client -n '__ztermc_using_msg; and test (__ztermc_msg_subcmd) = config-editor; and test (__ztermc_msg_pos_count) -eq 1' -f -a 'open close cancel revert validate save status set'
complete -c zterm-client -n '__ztermc_using_msg; and test (__ztermc_msg_subcmd) = module; and test (__ztermc_msg_pos_count) -eq 1' -f -a "$zterm_modules"
complete -c zterm-client -n '__ztermc_using_msg; and test (__ztermc_msg_subcmd) = module; and test (__ztermc_msg_pos_count) -eq 2' -f -a 'on off toggle'
