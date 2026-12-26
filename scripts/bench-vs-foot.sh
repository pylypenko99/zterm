#!/usr/bin/env bash
# Reproducible headless cage benchmark comparing zterm vs foot across VT payloads.
# Usage: ./scripts/bench-vs-foot.sh [--mb=16] [--runs=1] [--scale=1.0] [--payload=all] [--zterm=./zig-out/bin/zterm] [--foot=foot]
set -euo pipefail

MB=16
RUNS=1
SCALE=""
PAYLOAD="all"
ZTERM_BIN="./zig-out/bin/zterm"
FOOT_BIN="foot"

for arg in "$@"; do
    case "$arg" in
        --mb=*) MB="${arg#--mb=}" ;;
        --runs=*) RUNS="${arg#--runs=}" ;;
        --scale=*) SCALE="${arg#--scale=}" ;;
        --payload=*) PAYLOAD="${arg#--payload=}" ;;
        --zterm=*) ZTERM_BIN="${arg#--zterm=}" ;;
        --foot=*) FOOT_BIN="${arg#--foot=}" ;;
        --help|-h)
            echo "Usage: $0 [--mb=16] [--runs=1] [--scale=1.25] [--payload=all|short|...] [--zterm=./zig-out/bin/zterm] [--foot=foot]"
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
ZTERM_BIN="$(realpath "$ZTERM_BIN")"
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

cat > "$WORK/measure.py" <<'EOF'
import glob, os, sys, time
rlog = sys.argv[1]
argv = sys.argv[2:]
clk = os.sysconf("SC_CLK_TCK")
t0 = time.monotonic()
pid = os.fork()
if pid == 0:
    os.execvp(argv[0], argv)
last_threads = {}
while True:
    try:
        for p in glob.glob(f"/proc/{pid}/task/*/stat"):
            s = open(p).read()
            i2 = s.rfind(")")
            rest = s[i2 + 2 :].split()
            tid = os.path.basename(os.path.dirname(p))
            last_threads[tid] = (int(rest[11]) / clk, int(rest[12]) / clk)
    except Exception:
        pass
    wpid, _, ru = os.wait4(pid, os.WNOHANG)
    if wpid == pid:
        break
    time.sleep(0.015)
dt = time.monotonic() - t0
tu = sum(v[0] for v in last_threads.values())
ts = sum(v[1] for v in last_threads.values())
with open(rlog, "w") as out:
    out.write(f"{tu:.3f} {ts:.3f} {tu + ts:.3f} {ru.ru_utime + ru.ru_stime:.3f} {dt:.3f}\n")
EOF

python3 - "$WORK" "$MB" "$RUNS" "$SCALE" "$PAYLOAD" "$ZTERM_BIN" "$FOOT_BIN" <<'EOF'
import os, statistics, subprocess, sys

work, mb_s, runs_s, scale, filt, zterm_bin, foot_bin = sys.argv[1:8]
mb = int(mb_s)
runs = max(1, int(runs_s))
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
selected = list(payloads.keys()) if filt == "all" else [p for p in filt.split(",") if p in payloads]
for name in selected:
    unit = payloads[name]
    with open(f"{work}/payloads/{name}.bin", "wb") as f:
        f.write((unit * (target // len(unit) + 1))[:target])

def run_one(term, name, run_idx):
    payload = f"{work}/payloads/{name}.bin"
    blog = f"{work}/{term}_{name}_{run_idx}.bench"
    rlog = f"{work}/{term}_{name}_{run_idx}.ru"
    if term == "zterm":
        inner = ["python3", f"{work}/measure.py", rlog, zterm_bin, "-W", "120x32", "--", "sh", "-c", f"{work}/feeder '{payload}' 2>'{blog}'"]
    else:
        inner = ["python3", f"{work}/measure.py", rlog, foot_bin, "--window-size-chars=120x32", "-e", "sh", "-c", f"{work}/feeder '{payload}' 2>'{blog}'"]
    if scale:
        sh_path = f"{work}/run_{term}_{name}_{run_idx}.sh"
        with open(sh_path, "w") as f:
            f.write("#!/bin/sh\n")
            f.write(f"wlr-randr --output HEADLESS-1 --scale {scale} 2>/dev/null || true\n")
            f.write("exec " + " ".join(repr(x) for x in inner) + "\n")
        os.chmod(sh_path, 0o755)
        cmd = ["cage", "-s", "--", sh_path]
    else:
        cmd = ["cage", "-s", "--"] + inner

    env = dict(os.environ)
    env.pop("WAYLAND_DISPLAY", None)
    env.update({"WLR_BACKENDS": "headless", "WLR_RENDERER": "pixman", "WLR_LIBINPUT_NO_DEVICES": "1"})
    try:
        subprocess.run(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
    except subprocess.TimeoutExpired:
        return None
    if not os.path.exists(blog) or not os.path.exists(rlog):
        return None
    bparts = open(blog).read().strip().split()
    rparts = open(rlog).read().strip().split()
    if len(bparts) < 4 or len(rparts) < 5:
        return None
    return (float(bparts[3]), float(rparts[0]), float(rparts[1]), float(rparts[2]), float(rparts[3]))

scale_lbl = f", scale={scale}" if scale else ""
print(f"| Payload ({mb} MiB, runs={runs}{scale_lbl}) | zterm MiB/s | zterm CPU (u/s/tot) | foot MiB/s | foot CPU (u/s/tot) |")
print("|---|---:|---:|---:|---:|")
for name in selected:
    res = {}
    for term in ("zterm", "foot"):
        vals = [v for i in range(runs) if (v := run_one(term, name, i)) is not None]
        if vals:
            res[term] = tuple(statistics.median(v[k] for v in vals) for k in range(5))
        else:
            res[term] = None
    def fmt(t):
        if t is None: return "err", "err"
        return f"{t[0]:.2f}", f"{t[1]:.2f}/{t[2]:.2f}/{t[3]:.2f}s (all {t[4]:.2f}s)"
    zm, zc = fmt(res["zterm"])
    fm, fc = fmt(res["foot"])
    print(f"| `{name}` | {zm} | {zc} | {fm} | {fc} |")
EOF
