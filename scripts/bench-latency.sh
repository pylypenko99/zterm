#!/usr/bin/env bash
# Reproducible headless cage key-to-screen latency measurement for zterm.
# Usage: ./scripts/bench-latency.sh [--samples=40] [--zterm=./zig-out/bin/zterm]
set -euo pipefail

SAMPLES=40
ZTERM_BIN="./zig-out/bin/zterm"

for arg in "$@"; do
    case "$arg" in
        --samples=*) SAMPLES="${arg#--samples=}" ;;
        --zterm=*) ZTERM_BIN="${arg#--zterm=}" ;;
        --help|-h)
            echo "Usage: $0 [--samples=40] [--zterm=./zig-out/bin/zterm]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

if ! command -v cage >/dev/null 2>&1; then
    echo "Missing required tool: cage" >&2
    exit 1
fi
if [[ ! -x "$ZTERM_BIN" ]]; then
    echo "zterm binary not found or not executable: $ZTERM_BIN" >&2
    exit 1
fi
ZTERM_BIN="$(realpath "$ZTERM_BIN")"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/zterm-latency.XXXXXX")
SOCK="$WORK/zterm.sock"
OUT="$WORK/latency.txt"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/driver.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
"$ZTERM_BIN" --server="$SOCK" --latency-log >/dev/null 2>"$WORK/server.log" &
SPID=\$!
trap 'kill "\$SPID" 2>/dev/null || true; wait "\$SPID" 2>/dev/null || true' EXIT

for _ in \$(seq 1 50); do
    [[ -S "$SOCK" ]] && break
    sleep 0.05
done

"$ZTERM_BIN" --client="$SOCK" -- /bin/sh -c 'stty raw -echo; exec cat' >/dev/null 2>&1 &
for _ in \$(seq 1 60); do
    if "$ZTERM_BIN" msg --socket="$SOCK" ls 2>/dev/null | grep -q '^win '; then break; fi
    sleep 0.05
done

for _ in \$(seq 1 "$SAMPLES"); do
    "$ZTERM_BIN" msg --socket="$SOCK" send-text x >/dev/null
    sleep 0.025
done
sleep 0.1
"$ZTERM_BIN" msg --socket="$SOCK" latency > "$OUT"
EOF
chmod +x "$WORK/driver.sh"

timeout 60 env -u WAYLAND_DISPLAY WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 cage -s -- "$WORK/driver.sh" >/dev/null 2>&1 || true

if [[ -s "$OUT" ]]; then
    cat "$OUT"
else
    echo "No latency output produced. Server log:" >&2
    cat "$WORK/server.log" >&2 || true
    exit 1
fi
