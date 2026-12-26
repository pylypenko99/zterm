# zterm shell integration for Zsh (OSC 133 prompt/command/output markers + OSC 7 CWD)
[[ -o interactive ]] || return 0
[[ -n "${ZTERM_SHELL_INTEGRATION_LOADED:-}" ]] && return 0
ZTERM_SHELL_INTEGRATION_LOADED=1

autoload -Uz add-zsh-hook

typeset -g __zterm_cmd_running=0

__zterm_osc7_urlencode() {
    emulate -L zsh
    setopt extendedglob
    local LC_ALL=C s="$1" out="" i ch hex
    for (( i = 1; i <= ${#s}; i++ )); do
        ch="${s[i]}"
        case "$ch" in
            [a-zA-Z0-9._~/-]) out+="$ch" ;;
            *)
                printf -v hex '%%%02X' "'$ch"
                out+="$hex"
                ;;
        esac
    done
    print -rn -- "$out"
}

__zterm_precmd() {
    local exit_status=$?
    if (( __zterm_cmd_running )); then
        __zterm_cmd_running=0
        builtin printf '\033]133;D;%d\007' "$exit_status"
    fi
    local enc
    enc="$(__zterm_osc7_urlencode "$PWD")"
    builtin printf '\033]7;file://%s%s\007' "${HOST:-}" "$enc"
    builtin printf '\033]133;A\007'
    if [[ "$PROMPT" != *"133;B"* ]]; then
        PROMPT="${PROMPT}%{\033]133;B\007%}"
    fi
}

__zterm_preexec() {
    __zterm_cmd_running=1
    builtin printf '\033]133;C\007'
}

add-zsh-hook precmd __zterm_precmd
add-zsh-hook preexec __zterm_preexec
