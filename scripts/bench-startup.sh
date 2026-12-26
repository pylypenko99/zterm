#!/usr/bin/env bash
# Reproducible headless cage benchmark measuring child_start and first_frame times.
# Usage: ./scripts/bench-startup.sh [--runs=7] [--hold-ms=40] [--zterm=./zig-out/bin/zterm] [--client=./zig-out/bin/zterm-client] [--foot=foot] [--footclient=footclient]
set -euo pipefail

RUNS=7
HOLD_MS=40
ZTERM_BIN="./zig-out/bin/zterm"
CLIENT_BIN="./zig-out/bin/zterm-client"
FOOT_BIN="foot"
FOOTCLIENT_BIN="footclient"

for arg in "$@"; do
    case "$arg" in
        --runs=*) RUNS="${arg#--runs=}" ;;
        --hold-ms=*) HOLD_MS="${arg#--hold-ms=}" ;;
        --zterm=*) ZTERM_BIN="${arg#--zterm=}" ;;
        --client=*) CLIENT_BIN="${arg#--client=}" ;;
        --foot=*) FOOT_BIN="${arg#--foot=}" ;;
        --footclient=*) FOOTCLIENT_BIN="${arg#--footclient=}" ;;
        --help|-h)
            echo "Usage: $0 [--runs=7] [--hold-ms=40] [--zterm=PATH] [--client=PATH] [--foot=BIN] [--footclient=BIN]"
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
if [[ -x "$CLIENT_BIN" ]]; then
    CLIENT_BIN="$(realpath "$CLIENT_BIN")"
else
    CLIENT_BIN=""
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/zterm-startup.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/stamp.c" <<'EOF'
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

int main(int argc, char **argv) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    long long ns = (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
    if (argc > 1) {
        FILE *fp = fopen(argv[1], "w");
        if (fp) {
            fprintf(fp, "%lld\n", ns);
            fclose(fp);
        }
    }
    if (argc > 2) {
        int ms = atoi(argv[2]);
        if (ms > 0) {
            struct timespec req = { ms / 1000, (ms % 1000) * 1000000L };
            nanosleep(&req, NULL);
        }
    }
    return 0;
}
EOF
gcc -O2 "$WORK/stamp.c" -o "$WORK/stamp"

RUNNER="$WORK/in_cage.py"
cat > "$RUNNER" <<'EOF'
import os, re, shutil, statistics, subprocess, sys, time

work, runs_s, hold_s, zterm, client_bin, foot_bin, footclient_bin = sys.argv[1:8]
runs = max(1, int(runs_s))
hold = str(max(0, int(hold_s)))
stamp = os.path.join(work, "stamp")
slog = os.path.join(work, "startup.log")

def parse_first_frame(path):
    if not os.path.exists(path):
        return None
    txt = open(path).read()
    m = re.search(r"first_frame_ns=(\d+)", txt)
    return int(m.group(1)) if m else None

def fmt(vals):
    if not vals:
        return "n/a"
    return f"{statistics.median(vals):.2f} ms (min {min(vals):.2f})"

def run_standalone(label, extra_env=None, hold_ms=hold):
    env = dict(os.environ)
    env["ZTERM_STARTUP_LOG"] = slog
    if extra_env:
        env.update(extra_env)
    # Warmup
    if os.path.exists(slog): os.unlink(slog)
    subprocess.run([zterm, "--", stamp, os.path.join(work, "warm"), hold_ms],
                   env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    cs, ff = [], []
    for i in range(runs):
        ts = os.path.join(work, f"ts_{i}")
        if os.path.exists(ts): os.unlink(ts)
        if os.path.exists(slog): os.unlink(slog)
        t0 = time.monotonic_ns()
        subprocess.run([zterm, "--", stamp, ts, hold_ms],
                       env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if os.path.exists(ts):
            cs.append((int(open(ts).read().strip()) - t0) / 1e6)
        fns = parse_first_frame(slog)
        if fns is not None:
            ff.append((fns - t0) / 1e6)
    print(f"| {label} | {fmt(cs)} | {fmt(ff)} | — |")

def run_client(label, cmd_prefix, sock, hold_ms=hold):
    # Warmup
    if os.path.exists(slog): os.unlink(slog)
    subprocess.run(cmd_prefix + ["--", stamp, os.path.join(work, "warm"), hold_ms],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    cs, ff = [], []
    for i in range(runs):
        ts = os.path.join(work, f"ts_c_{i}")
        if os.path.exists(ts): os.unlink(ts)
        if os.path.exists(slog): os.unlink(slog)
        t0 = time.monotonic_ns()
        subprocess.run(cmd_prefix + ["--", stamp, ts, hold_ms],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if os.path.exists(ts):
            cs.append((int(open(ts).read().strip()) - t0) / 1e6)
        fns = parse_first_frame(slog)
        if fns is not None:
            ff.append((fns - t0) / 1e6)
    print(f"| {label} | {fmt(cs)} | {fmt(ff)} | — |")

def run_foot_ref(label, cmd_builder):
    # Warmup
    subprocess.run(cmd_builder(os.path.join(work, "warm")),
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    cs, se = [], []
    for i in range(runs):
        ts = os.path.join(work, f"ts_f_{i}")
        if os.path.exists(ts): os.unlink(ts)
        t0 = time.monotonic_ns()
        subprocess.run(cmd_builder(ts), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        t1 = time.monotonic_ns()
        se.append((t1 - t0) / 1e6)
        if os.path.exists(ts):
            cs.append((int(open(ts).read().strip()) - t0) / 1e6)
    print(f"| {label} | {fmt(cs)} | n/a | {fmt(se)} |")

print(f"| Mode (runs={runs}, hold={hold} ms) | child_start | first_frame | spawn+exit (no hold) |")
print("|---|---:|---:|---:|")

run_standalone("zterm standalone (warm cache)")
run_standalone("zterm standalone (cold cache)", {"ZTERM_NO_FONT_CACHE": "1"})

sock = os.path.join(work, "zterm.sock")
senv = dict(os.environ)
senv["ZTERM_STARTUP_LOG"] = slog
srv = subprocess.Popen([zterm, f"--server={sock}"], env=senv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(200):
        if os.path.exists(sock):
            break
        time.sleep(0.005)
    run_client("zterm --client (warm server)", [zterm, f"--client={sock}"], sock)
    if client_bin:
        run_client("zterm-client (warm server)", [client_bin, f"--socket={sock}"], sock)
finally:
    srv.terminate()
    srv.wait()

if shutil.which(foot_bin):
    run_foot_ref("foot standalone", lambda ts: [foot_bin, "-e", stamp, ts])
if shutil.which(foot_bin) and shutil.which(footclient_bin):
    fsock = os.path.join(work, "foot.sock")
    fsrv = subprocess.Popen([foot_bin, f"--server={fsock}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(200):
            if os.path.exists(fsock):
                break
            time.sleep(0.005)
        run_foot_ref("footclient (warm server)", lambda ts: [footclient_bin, f"--server-socket={fsock}", stamp, ts])
    finally:
        fsrv.terminate()
        fsrv.wait()
EOF

export -n WAYLAND_DISPLAY 2>/dev/null || true
unset WAYLAND_DISPLAY
export WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1
cage -s -- python3 "$RUNNER" "$WORK" "$RUNS" "$HOLD_MS" "$ZTERM_BIN" "$CLIENT_BIN" "$FOOT_BIN" "$FOOTCLIENT_BIN" 2>/dev/null
