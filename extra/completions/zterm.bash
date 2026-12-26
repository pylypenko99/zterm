# Bash completion for zterm

_zterm() {
    local cur prev words cword
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"

    local top_opts="-h --help -v --version --init-config --init-config= --force --shell --shell= --opacity= --opacity-cells --blur --renderer= --theme= --config= -W --window-size-chars --window-size-chars= --history= --latency-log --restore-session --restore-session= --session= --server --server= --client --client= -e"
    local msg_cmds="ls new-window reload-config notify new-tab split close-pane set-theme set-font-size set-opacity send-text get-text latency save-session restore-session modules module"
    local modules="links hints search vi_mode command_palette mux shell_integration notifications paste_guard graphics boxdraw ligatures color_emoji primary_selection fractional_scale ime appearance theme ipc font_cache renderer kitty_keyboard"

    if [[ "${COMP_WORDS[1]}" == "init-config" ]]; then
        case "$cur" in
            --config=*)
                COMPREPLY=( $(compgen -P "--config=" -f -- "${cur#--config=}") )
                ;;
            *)
                COMPREPLY=( $(compgen -W "-h --help -f --force --config=" -- "$cur") )
                ;;
        esac
        return 0
    fi

    if [[ "${COMP_WORDS[1]}" == "msg" ]]; then
        if [[ "$cur" == --socket=* ]]; then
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
            split)
                [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "horizontal vertical" -- "$cur") )
                ;;
            set-theme)
                [[ ${#pos[@]} -eq 1 ]] && COMPREPLY=( $(compgen -W "dark light" -- "$cur") )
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
        -W|--window-size-chars)
            return 0
            ;;
    esac

    case "$cur" in
        --renderer=*)
            COMPREPLY=( $(compgen -P "--renderer=" -W "shm gpu auto" -- "${cur#--renderer=}") )
            return 0
            ;;
        --theme=*)
            COMPREPLY=( $(compgen -P "--theme=" -W "dark light" -- "${cur#--theme=}") )
            return 0
            ;;
        --config=*)
            COMPREPLY=( $(compgen -P "--config=" -f -- "${cur#--config=}") )
            return 0
            ;;
        --init-config=*)
            COMPREPLY=( $(compgen -P "--init-config=" -f -- "${cur#--init-config=}") )
            return 0
            ;;
    esac

    if [[ $COMP_CWORD -eq 1 ]]; then
        COMPREPLY=( $(compgen -W "init-config msg $top_opts" -- "$cur") )
    else
        COMPREPLY=( $(compgen -W "$top_opts" -- "$cur") )
    fi
}

complete -F _zterm zterm
