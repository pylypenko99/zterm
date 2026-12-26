# zterm shell integration for Bash (OSC 133 prompt/command/output markers + OSC 7 CWD)
# Guard against non-interactive shells and double-sourcing.
case $- in
    *i*) ;;
    *) return 0 2>/dev/null || exit 0 ;;
esac

# When launched via `zterm` auto_inject (`bash --init-file zterm.bash`),
# load the user's normal bashrc files first so their prompt and aliases stay intact.
if [[ -n "${ZTERM_BASH_INJECT:-}" ]]; then
    unset ZTERM_BASH_INJECT
    [[ -r /etc/bash.bashrc ]] && . /etc/bash.bashrc
    if [[ -r "$HOME/.bashrc" ]]; then
        . "$HOME/.bashrc"
    elif [[ -r "$HOME/.bash_profile" ]]; then
        . "$HOME/.bash_profile"
    fi
fi

[[ -n "${ZTERM_SHELL_INTEGRATION_LOADED:-}" ]] && return 0 2>/dev/null
ZTERM_SHELL_INTEGRATION_LOADED=1

__zterm_cmd_running=0
__zterm_osc7_urlencode() {
    local s="$1" out="" i ch hex LC_ALL=C
    local len=${#s}
    for ((i = 0; i < len; i++)); do
        ch="${s:i:1}"
        case "$ch" in
            [a-zA-Z0-9._~/-]) out+="$ch" ;;
            *)
                printf -v hex '%%%02X' "'$ch"
                out+="$hex"
                ;;
        esac
    done
    printf '%s' "$out"
}

__zterm_precmd() {
    local status=$?
    if (( __zterm_cmd_running )); then
        __zterm_cmd_running=0
        printf '\033]133;D;%d\007' "$status"
    fi
    local host="${HOSTNAME:-}"
    local enc
    enc="$(__zterm_osc7_urlencode "$PWD")"
    printf '\033]7;file://%s%s\007' "$host" "$enc"
    printf '\033]133;A\007'
}

__zterm_preexec() {
    # Skip invocations emitted by PROMPT_COMMAND itself.
    if [[ "${BASH_COMMAND:-}" == "__zterm_precmd"* ]]; then
        return
    fi
    if (( ! __zterm_cmd_running )); then
        __zterm_cmd_running=1
        printf '\033]133;C\007'
    fi
}

# Append B marker at the end of PS1 so the prompt boundary is marked.
if [[ "$PS1" != *"133;B"* ]]; then
    PS1="${PS1}\[\033]133;B\007\]"
fi

if [[ -z "${PROMPT_COMMAND:-}" ]]; then
    PROMPT_COMMAND="__zterm_precmd"
elif [[ "$PROMPT_COMMAND" != *"__zterm_precmd"* ]]; then
    PROMPT_COMMAND="__zterm_precmd;${PROMPT_COMMAND}"
fi

trap '__zterm_preexec' DEBUG
