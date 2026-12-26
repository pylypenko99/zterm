# zterm Zsh auto-injection shim (.zshrc)
# Restores the user's original ZDOTDIR, sources their .zshrc, then loads zterm.zsh.
if [[ -n "${ZTERM_ORIG_ZDOTDIR+x}" ]]; then
    export ZDOTDIR="$ZTERM_ORIG_ZDOTDIR"
    unset ZTERM_ORIG_ZDOTDIR
else
    unset ZDOTDIR
fi
if [[ -r "${ZDOTDIR:-$HOME}/.zshrc" ]]; then
    . "${ZDOTDIR:-$HOME}/.zshrc"
fi
if [[ -n "${ZTERM_SHELL_INTEGRATION_SCRIPT:-}" && -r "$ZTERM_SHELL_INTEGRATION_SCRIPT" ]]; then
    . "$ZTERM_SHELL_INTEGRATION_SCRIPT"
fi
