# Bash completion for zterm-client

_zterm_client() {
    local cur prev
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"

    local top_opts="-h --help -v --version -s --socket --socket= --server-socket --server-socket= --profile --profile= --attach --attach= --session-name --session-name= -d --working-directory --working-directory= -e --"
    local msg_cmds="ls sessions ls-sessions detach attach kill-session themes install-theme profiles new-window reload-config notify new-tab split resize-pane tabs rename-tab pin-tab move-tab broadcast close-pane set-theme config-editor set-font-size font-rendering set-opacity send-text get-text latency save-session restore-session modules module"
    local modules="links hints search vi_mode command_palette mux scrollbar shell_integration notifications paste_guard graphics boxdraw ligatures color_emoji primary_selection fractional_scale ime appearance theme ipc font_cache renderer kitty_keyboard"
    local themes="dark light auto zterm-dark zterm-light foot catppuccin-mocha catppuccin-latte gruvbox-dark nord tokyo-night dracula solarized-light"

    if [[ "${COMP_WORDS[1]}" == "msg" ]]; then
        if [[ "$cur" == --socket=* ]]; then
            COMPREPLY=( $(compgen -P "--socket=" -f -- "${cur#--socket=}") )
            return 0
        fi
        local pos=()
        local i
        for ((i = 2; i < COMP_CWORD; i++)); do
            [[ "${COMP_WORDS[i]}" == --socket=* ]] && continue
            pos+=("${COMP_WORDS[i]}")
        done
        if [[ ${#pos[@]} -eq 0 ]]; then
            COMPREPLY=( $(compgen -W "--socket= $msg_cmds" -- "$cur") )
            return 0
        fi
        case "${pos[0]}" in
            new-window|new-tab)
                case "$cur" in
                    --cwd=*) COMPREPLY=( $(compgen -P "--cwd=" -d -- "${cur#--cwd=}") ) ;;
                    *) COMPREPLY=( $(compgen -W "--profile= --cwd=" -- "$cur") ) ;;
                esac
                ;;
            split)
                case "$cur" in
                    --cwd=*) COMPREPLY=( $(compgen -P "--cwd=" -d -- "${cur#--cwd=}") ) ;;
                    *) COMPREPLY=( $(compgen -W "horizontal vertical --cwd=" -- "$cur") ) ;;
                esac
                ;;
            resize-pane) [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "left right up down" -- "$cur") ) ;;
            move-tab) [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "left right" -- "$cur") ) ;;
            pin-tab|broadcast) [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "on off toggle" -- "$cur") ) ;;
            set-theme) [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "$themes" -- "$cur") ) ;;
            config-editor) [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "open close cancel revert validate save status set" -- "$cur") ) ;;
            install-theme) [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -f -- "$cur") ) ;;
            module)
                if [[ ${#pos[@]} -eq 1 ]]; then
                    COMPREPLY=( $(compgen -W "$modules" -- "$cur") )
                elif [[ ${#pos[@]} -eq 2 ]]; then
                    COMPREPLY=( $(compgen -W "on off toggle" -- "$cur") )
                fi
                ;;
        esac
        return 0
    fi

    case "$prev" in
        -d|--working-directory) COMPREPLY=( $(compgen -d -- "$cur") ); return 0 ;;
        -s|--socket|--server-socket) COMPREPLY=( $(compgen -f -- "$cur") ); return 0 ;;
        --profile|--attach|--session-name) return 0 ;;
    esac

    case "$cur" in
        --working-directory=*) COMPREPLY=( $(compgen -P "--working-directory=" -d -- "${cur#--working-directory=}") ); return 0 ;;
        --socket=*) COMPREPLY=( $(compgen -P "--socket=" -f -- "${cur#--socket=}") ); return 0 ;;
        --server-socket=*) COMPREPLY=( $(compgen -P "--server-socket=" -f -- "${cur#--server-socket=}") ); return 0 ;;
    esac

    if [[ $COMP_CWORD -eq 1 ]]; then
        COMPREPLY=( $(compgen -W "msg $top_opts" -- "$cur") )
    else
        COMPREPLY=( $(compgen -W "$top_opts" -- "$cur") )
    fi
}

complete -F _zterm_client zterm-client
