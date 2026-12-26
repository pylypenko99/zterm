# Bash completion for zterm

_zterm() {
    local cur prev
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"

    local top_opts="-h --help -v --version --init-config --init-config= --force --config --config= --config-editor --check-config --check-config= --shell --shell= -d --working-directory --working-directory= --opacity= --opacity-cells --blur --renderer= --theme= -W --window-size-chars --window-size-chars= --history= --latency-log --restore-session --restore-session= --session= --server --server= --client --client= --attach --attach= --session-name --session-name= --profile --profile= --list-profiles -e"
    local msg_cmds="ping quit shutdown ls sessions ls-sessions detach attach kill-session themes install-theme profiles new-window reload-config notify new-tab split resize-pane tabs rename-tab pin-tab move-tab broadcast close-pane set-theme config-editor set-font-size font-rendering set-opacity send-text get-text latency save-session restore-session modules module"
    local modules="links hints search vi_mode command_palette mux scrollbar shell_integration notifications paste_guard graphics boxdraw ligatures color_emoji primary_selection fractional_scale ime appearance theme ipc font_cache renderer kitty_keyboard"
    local themes="dark light auto zterm-dark zterm-light foot catppuccin-mocha catppuccin-latte gruvbox-dark nord tokyo-night dracula solarized-light"

    if [[ "${COMP_WORDS[1]}" == "init-config" ]]; then
        case "$cur" in
            --config=*) COMPREPLY=( $(compgen -P "--config=" -f -- "${cur#--config=}") ) ;;
            *) COMPREPLY=( $(compgen -W "-h --help -f --force --config=" -- "$cur") ) ;;
        esac
        return 0
    fi

    if [[ "${COMP_WORDS[1]}" == "settings" ]]; then
        case "$cur" in
            --config=*) COMPREPLY=( $(compgen -P "--config=" -f -- "${cur#--config=}") ) ;;
            *) COMPREPLY=( $(compgen -W "-h --help --config=" -- "$cur") ) ;;
        esac
        return 0
    fi

    if [[ "${COMP_WORDS[1]}" == "theme" ]]; then
        if [[ $COMP_CWORD -eq 2 ]]; then
            COMPREPLY=( $(compgen -W "list install remove" -- "$cur") )
        elif [[ "${COMP_WORDS[2]}" == "install" ]]; then
            case "$cur" in
                --name=*) return 0 ;;
                *) COMPREPLY=( $(compgen -f -- "$cur") ) ;;
            esac
        elif [[ "${COMP_WORDS[2]}" == "remove" ]]; then
            COMPREPLY=( $(compgen -W "$themes" -- "$cur") )
        fi
        return 0
    fi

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
                    --profile=*) return 0 ;;
                    *) COMPREPLY=( $(compgen -W "--profile= --cwd=" -- "$cur") ) ;;
                esac
                ;;
            split)
                case "$cur" in
                    --cwd=*) COMPREPLY=( $(compgen -P "--cwd=" -d -- "${cur#--cwd=}") ) ;;
                    *) COMPREPLY=( $(compgen -W "horizontal vertical --cwd=" -- "$cur") ) ;;
                esac
                ;;
            resize-pane)
                [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "left right up down" -- "$cur") )
                ;;
            move-tab)
                [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "left right" -- "$cur") )
                ;;
            pin-tab|broadcast)
                [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "on off toggle" -- "$cur") )
                ;;
            set-theme)
                [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "$themes" -- "$cur") )
                ;;
            config-editor)
                [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "open close cancel revert validate save status set" -- "$cur") )
                ;;
            install-theme)
                [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -f -- "$cur") )
                ;;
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
        --shell)
            COMPREPLY=( $(compgen -c -- "$cur") )
            return 0
            ;;
        -d|--working-directory)
            COMPREPLY=( $(compgen -d -- "$cur") )
            return 0
            ;;
        --config)
            COMPREPLY=( $(compgen -f -- "$cur") )
            return 0
            ;;
        -W|--window-size-chars|--profile|--attach|--session-name)
            return 0
            ;;
    esac

    case "$cur" in
        --renderer=*) COMPREPLY=( $(compgen -P "--renderer=" -W "opengl vulkan shm gpu auto" -- "${cur#--renderer=}") ); return 0 ;;
        --theme=*) COMPREPLY=( $(compgen -P "--theme=" -W "dark light auto" -- "${cur#--theme=}") ); return 0 ;;
        --working-directory=*) COMPREPLY=( $(compgen -P "--working-directory=" -d -- "${cur#--working-directory=}") ); return 0 ;;
        --config=*) COMPREPLY=( $(compgen -P "--config=" -f -- "${cur#--config=}") ); return 0 ;;
        --check-config=*) COMPREPLY=( $(compgen -P "--check-config=" -f -- "${cur#--check-config=}") ); return 0 ;;
        --init-config=*) COMPREPLY=( $(compgen -P "--init-config=" -f -- "${cur#--init-config=}") ); return 0 ;;
        --restore-session=*) COMPREPLY=( $(compgen -P "--restore-session=" -f -- "${cur#--restore-session=}") ); return 0 ;;
        --session=*) COMPREPLY=( $(compgen -P "--session=" -f -- "${cur#--session=}") ); return 0 ;;
    esac

    if [[ $COMP_CWORD -eq 1 ]]; then
        COMPREPLY=( $(compgen -W "init-config settings theme msg $top_opts" -- "$cur") )
    else
        COMPREPLY=( $(compgen -W "$top_opts" -- "$cur") )
    fi
}

complete -F _zterm zterm
