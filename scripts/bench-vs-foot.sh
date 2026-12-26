#!/usr/bin/env bash
# Reproducible headless cage benchmark comparing zterm vs foot across 7 VT payloads.
# Usage: ./scripts/bench-vs-foot.sh [--mb=16] [--zterm=./zig-out/bin/zterm] [--foot=foot]
set -euo pipefail

MB=16
ZTERM_BIN="./zig-out/bin/zterm"
FOOT_BIN="foot"
OUT_FORMAT="markdown"

for arg in "$@"; do
    case "$arg" in
        --mb=*) MB="${arg#--mb=}" ;;
        --zterm=*) ZTERM_BIN="${arg#--zterm=}" ;;
        --foot=*) FOOT_BIN="${arg#--foot=}" ;;
        --help|-h)
            echo "Usage: $0 [--mb=16] [--zterm=./zig-out/bin/zterm] [--foot=foot]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

for tool in cage python3 gcc; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Missing required tool: $tool" >&2
        exit 1
    fi
done
if [[ ! -x "$ZTERM_BIN" ]]; then
    echo "zterm binary not found or not executable: $ZTERM_BIN" >&2
    exit 1
fi
if ! command -v "$FOOT_BIN" >/dev/null 2>&1; then
    echo "foot binary not found: $FOOT_BIN" >&2
    exit 1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/zterm-vs-foot.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/feeder.c" <<'EOF'
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static double now_s(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    int fd = open(argv[1], O_RDONLY);
    if (fd < 0) { perror("open payload"); return 3; }

    struct termios oldt, raw;
    tcgetattr(STDIN_FILENO, &oldt);
    raw = oldt;
    raw.c_lflag &= (tcflag_t)~(ICANON | ECHO);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);

    size_t cap = 64 * 1024;
    char *buf = malloc(cap);
    if (!buf) return 4;

    double t0 = now_s();
    size_t total = 0;
    ssize_t n;
    while ((n = read(fd, buf, cap)) > 0) {
        size_t off = 0;
        while (off < (size_t)n) {
            ssize_t w = write(STDOUT_FILENO, buf + off, (size_t)n - off);
            if (w <= 0) { if (errno == EINTR) continue; break; }
            off += (size_t)w;
        }
        total += (size_t)n;
    }
    /* DSR sync barrier so the terminal finishes parsing and queuing the final frame. */
    const char dsr[] = "\x1b[6n";
    (void)!write(STDOUT_FILENO, dsr, sizeof(dsr) - 1);
    char rbuf[64];
    size_t rpos = 0;
    while (rpos < sizeof(rbuf) - 1) {
        ssize_t r = read(STDIN_FILENO, rbuf + rpos, 1);
        if (r <= 0) break;
        if (rbuf[rpos] == 'R') break;
        rpos++;
    }
    double dt = now_s() - t0;
    tcsetattr(STDIN_FILENO, TCSANOW, &oldt);
    free(buf);
    close(fd);

    double mib = (double)total / (1024.0 * 1024.0);
    fprintf(stderr, "BENCH %.3f %.6f %.2f\n", mib, dt, dt > 0 ? mib / dt : 0.0);
    return 0;
}
EOF
gcc -O2 "$WORK/feeder.c" -o "$WORK/feeder"

python3 - "$WORK" "$MB" <<'EOF'
import os, sys
work, mb = sys.argv[1], int(sys.argv[2])
target = mb * 1024 * 1024
payloads = {
    "ascii": b"The quick brown fox jumps over the lazy dog, then runs back again 0123456789\r\n",
    "short": b"y\r\n",
    "sgr": b"\x1b[38;2;10;200;30mab\x1b[48;5;17mcd\x1b[1;4mef\x1b[0m ",
    "cyrillic": "Швидкий термінал мовою Zig без зайвих копіювань\r\n".encode("utf-8"),
    "cjk": "高速な端末エミュレータ\r\n".encode("utf-8"),
    "cursor": b"\x1b[12;40Hx\x1b[3;7Hyz\x1b[K",
    "scroll_region": b"\x1b[2;30r\x1b[30;1Hline\n\x1b[r",
}
os.makedirs(f"{work}/payloads", exist_ok=True)
for name, unit in payloads.items():
    data = unit * (target // len(unit) + 1)
    with open(f"{work}/payloads/{name}.bin", "wb") as f:
        f.write(data[:target])
EOF

run_one() {
    local term="$1"
    local name="$2"
    local payload="$WORK/payloads/${name}.bin"
    local log="$WORK/${term}_${name}.log"
    local cmd=()
    if [[ "$term" == "zterm" ]]; then
        cmd=(env -u WAYLAND_DISPLAY WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 cage -s -- "$ZTERM_BIN" -W 120x32 -- sh -c "$WORK/feeder '$payload' 2>'$log'")
    else
        cmd=(env -u WAYLAND_DISPLAY WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 cage -s -- "$FOOT_BIN" --window-size-chars=120x32 -e sh -c "$WORK/feeder '$payload' 2>'$log'")
    fi
    timeout 60 "${cmd[@]}" >/dev/null 2>&1 || true
    awk '/^BENCH /{printf "%.1f", $4}' "$log" 2>/dev/null || echo "err"
}

echo "| Payload (${MB} MiB) | zterm (MiB/s) | foot (MiB/s) |"
echo "|---|---:|---:|"
for name in ascii short sgr cyrillic cjk cursor scroll_region; do
    zv=$(run_one zterm "$name")
    fv=$(run_one foot "$name")
    printf "| \`%s\` | %s | %s |\n" "$name" "$zv" "$fv"
done
