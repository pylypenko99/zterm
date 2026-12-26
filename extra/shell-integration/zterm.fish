# zterm shell integration for Fish (OSC 133 prompt/command/output markers + OSC 7 CWD)
status is-interactive; or exit 0
if set -q ZTERM_SHELL_INTEGRATION_LOADED
    exit 0
end
set -g ZTERM_SHELL_INTEGRATION_LOADED 1

function __zterm_osc7 --on-variable PWD --description 'Report CWD to zterm via OSC 7'
    set -l encoded (string escape --style=url -- "$PWD" | string replace -a '%2F' '/')
    printf '\033]7;file://%s%s\007' (prompt_hostname) "$encoded"
end

function __zterm_mark_prompt_start --on-event fish_prompt
    printf '\033]133;A\007'
end

function __zterm_mark_cmd_start --on-event fish_preexec
    printf '\033]133;C\007'
end

function __zterm_mark_cmd_end --on-event fish_postexec
    printf '\033]133;D;%d\007' $status
end

# Wrap fish_prompt once to emit OSC 133;B right after the prompt text.
if functions -q fish_prompt; and not functions -q __zterm_orig_fish_prompt
    functions -c fish_prompt __zterm_orig_fish_prompt
    function fish_prompt
        __zterm_orig_fish_prompt
        printf '\033]133;B\007'
    end
end

__zterm_osc7
