#!/usr/bin/env bash
# Reproducible laptop power benchmark comparing zterm SHM vs GPU (EGL/GLES2) backends.
# Uses hardware Intel RAPL counters, battery power_now (when discharging), process CPU%,
# voluntary context switches/s, RSS, and compositor CPU%.
# Usage: ./scripts/bench-power.sh [--runs=3] [--duration=5] [--settle=1.0] [--scale=1.0] [--zterm=./zig-out/bin/zterm] [--live]
set -euo pipefail

RUNS=3
DURATION=5
SETTLE=1.0
SCALE=""
ZTERM_BIN="./zig-out/bin/zterm"
LIVE=0

for arg in "$@"; do
    case "$arg" in
        --runs=*) RUNS="${arg#--runs=}" ;;
        --duration=*) DURATION="${arg#--duration=}" ;;
        --settle=*) SETTLE="${arg#--settle=}" ;;
        --scale=*) SCALE="${arg#--scale=}" ;;
        --zterm=*) ZTERM_BIN="${arg#--zterm=}" ;;
        --live) LIVE=1 ;;
        --help|-h)
            echo "Usage: $0 [--runs=3] [--duration=5] [--settle=1.0] [--scale=1.0] [--zterm=PATH] [--live]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

for tool in python3 gcc; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Missing required tool: $tool" >&2
        exit 1
    fi
done
if [[ "$LIVE" -eq 0 ]] && ! command -v cage >/dev/null 2>&1; then
    echo "Missing required tool: cage (or pass --live)" >&2
    exit 1
fi
if [[ ! -x "$ZTERM_BIN" ]]; then
    echo "zterm binary not found or not executable: $ZTERM_BIN" >&2
    exit 1
fi
ZTERM_BIN="$(realpath "$ZTERM_BIN")"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/zterm-power.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/steady.toml" <<'EOF'
[cursor.style]
blinking = "Off"
EOF

cat > "$WORK/blink.toml" <<'EOF'
[cursor.style]
blinking = "On"
blink_interval = 750
EOF

cat > "$WORK/gen.c" <<'EOF'
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static void sleep_ns(long ns) {
    struct timespec req = { ns / 1000000000L, ns % 1000000000L };
    nanosleep(&req, NULL);
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "idle";
    if (strcmp(mode, "idle") == 0) {
        const char *prompt = "user@laptop:~/Projects/zterm$ ";
        (void)!write(1, prompt, strlen(prompt));
        for (;;) sleep_ns(1000000000L);
    } else if (strcmp(mode, "typing") == 0) {
        /* 10 chars/s (~120 WPM) with newline every 72 chars */
        for (int i = 0;; i++) {
            char ch = (i % 72 == 71) ? '\n' : (char)('a' + (i % 26));
            (void)!write(1, &ch, 1);
            sleep_ns(100000000L);
        }
    } else if (strcmp(mode, "scroll_60hz") == 0) {
        /* 4 realistic ~78-byte unique log lines every 16.67 ms (240 lines/s @ 60 Hz cadence) */
        char chunk[4 * 96];
        unsigned long seq = 0;
        for (;;) {
            size_t off = 0;
            for (int j = 0; j < 4; j++, seq++) {
                off += (size_t)snprintf(chunk + off, sizeof(chunk) - off,
                    "[2026-12-26 17:00:00] INFO worker: processed batch #%06lu ok latency=0.42ms\r\n", seq % 1000000UL);
            }
            (void)!write(1, chunk, off);
            sleep_ns(16666667L);
        }
    } else if (strcmp(mode, "scroll_fast") == 0) {
        /* 1 realistic ~78-byte unique log line every 4 ms (250 lines/s, 250 Hz PTY wakeups) */
        char line[96];
        for (unsigned long seq = 0;; seq++) {
            int len = snprintf(line, sizeof(line),
                "[2026-12-26 17:00:00] INFO worker: processed batch #%06lu ok latency=0.42ms\r\n", seq % 1000000UL);
            (void)!write(1, line, (size_t)len);
            sleep_ns(4000000L);
        }
    }
    return 0;
}
EOF
gcc -O2 "$WORK/gen.c" -o "$WORK/gen"

RUNNER="$WORK/run.py"
cat > "$RUNNER" <<'EOF'
import os, statistics, subprocess, sys, time

work, runs_s, dur_s, settle_s, scale, zterm, live_s = sys.argv[1:8]
runs = max(1, int(runs_s))
dur = float(dur_s)
settle = float(settle_s)
live = live_s == "1"
gen = os.path.join(work, "gen")
steady_cfg = os.path.join(work, "steady.toml")
blink_cfg = os.path.join(work, "blink.toml")

if scale and not live:
    subprocess.run(["wlr-randr", "--output", "HEADLESS-1", "--scale", scale],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

RAPL_DOMAINS = [
    ("pkg", "/sys/class/powercap/intel-rapl:0"),
    ("core", "/sys/class/powercap/intel-rapl:0:0"),
    ("igpu", "/sys/class/powercap/intel-rapl:0:1"),
    ("dram", "/sys/class/powercap/intel-rapl:0:2"),
    ("psys", "/sys/class/powercap/intel-rapl:1"),
]

def read_int(path):
    try:
        return int(open(path).read().strip())
    except Exception:
        return None

def read_str(path):
    try:
        return open(path).read().strip()
    except Exception:
        return ""

rapl_avail = []
rapl_max = {}
for name, base in RAPL_DOMAINS:
    ep = os.path.join(base, "energy_uj")
    if os.path.exists(ep) and os.access(ep, os.R_OK):
        if read_int(ep) is not None:
            rapl_avail.append((name, ep))
            m = read_int(os.path.join(base, "max_energy_range_uj"))
            if m:
                rapl_max[name] = m

def read_rapl():
    return {name: read_int(ep) for name, ep in rapl_avail}

def rapl_delta_w(r0, r1, dt):
    out = {}
    for name, _ in rapl_avail:
        a, b = r0.get(name), r1.get(name)
        if a is None or b is None:
            continue
        d = b - a
        if d < 0 and name in rapl_max:
            d += rapl_max[name]
        if d >= 0:
            out[name] = d / (dt * 1e6)
    return out

def read_bat_w():
    st = read_str("/sys/class/power_supply/BAT0/status")
    if st == "Discharging":
        pw = read_int("/sys/class/power_supply/BAT0/power_now")
        if pw is not None and pw > 0:
            return pw / 1e6
    return None

def find_compositor_pid():
    if live:
        return None
    ppid = os.getppid()
    comm = read_str(f"/proc/{ppid}/comm")
    if comm.startswith("cage"):
        return ppid
    return None

comp_pid = find_compositor_pid()

def proc_stats(pid):
    if pid is None:
        return 0.0, 0, 0
    clk = os.sysconf("SC_CLK_TCK")
    cpu = 0.0
    vc = 0
    rss = 0
    try:
        for tid in os.listdir(f"/proc/{pid}/task"):
            s = open(f"/proc/{pid}/task/{tid}/stat").read()
            rest = s[s.rfind(")") + 2 :].split()
            cpu += (int(rest[11]) + int(rest[12])) / clk
            for line in open(f"/proc/{pid}/task/{tid}/status"):
                if line.startswith("voluntary_ctxt_switches:"):
                    vc += int(line.split()[1])
        for line in open(f"/proc/{pid}/status"):
            if line.startswith("VmRSS:"):
                rss = int(line.split()[1])
                break
    except Exception:
        pass
    return cpu, vc, rss

def cpu_model():
    try:
        for line in open("/proc/cpuinfo"):
            if line.startswith("model name"):
                return line.split(":", 1)[1].strip()
    except Exception:
        pass
    return "unknown"

bat_st = read_str("/sys/class/power_supply/BAT0/status") or "n/a"
ac_on = read_str("/sys/class/power_supply/AC/online")
power_src = f"Battery ({bat_st})" if bat_st == "Discharging" else f"AC (online={ac_on}, BAT0={bat_st})"
mode_lbl = "live Wayland" if live else "headless cage (WLR_RENDERER=gles2)"
if scale:
    mode_lbl += f", scale={scale}"
print(f"CPU: {cpu_model()}")
print(f"Compositor: {mode_lbl} | Power: {power_src} | runs={runs} duration={dur:.1f}s settle={settle:.1f}s")
print(f"RAPL domains: {', '.join(n for n, _ in rapl_avail) or 'none'}")
print()

scenarios = [
    ("idle", "idle", steady_cfg),
    ("idle_blink", "idle", blink_cfg),
    ("typing", "typing", steady_cfg),
    ("scroll_60hz", "scroll_60hz", steady_cfg),
    ("scroll_fast", "scroll_fast", steady_cfg),
]

def run_trial(backend, gen_mode, cfg_path):
    p = subprocess.Popen(
        [zterm, f"--config={cfg_path}", f"--renderer={backend}", "-W", "120x32", "--", gen, gen_mode],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    time.sleep(settle)
    r0 = read_rapl()
    c0, v0, _ = proc_stats(p.pid)
    g0, _, _ = proc_stats(comp_pid)
    t0 = time.monotonic()
    time.sleep(dur)
    t1 = time.monotonic()
    g1, _, _ = proc_stats(comp_pid)
    c1, v1, rss = proc_stats(p.pid)
    r1 = read_rapl()
    bat = read_bat_w()
    p.terminate()
    err = p.stderr.read().decode("utf-8", "replace")
    p.wait(timeout=5)
    if backend == "gpu" and "falling back to wl_shm" in err:
        raise RuntimeError(f"zterm --renderer=gpu fell back to wl_shm: {err.strip()}")
    dt = max(1e-6, t1 - t0)
    w = rapl_delta_w(r0, r1, dt)
    return {
        "pkg": w.get("pkg"),
        "core": w.get("core"),
        "igpu": w.get("igpu"),
        "dram": w.get("dram"),
        "psys": w.get("psys"),
        "bat": bat,
        "cpu": (c1 - c0) / dt * 100.0,
        "comp_cpu": (g1 - g0) / dt * 100.0 if comp_pid is not None else None,
        "vcsw": (v1 - v0) / dt,
        "rss": rss / 1024.0,
    }

def med(items, key):
    vals = [x[key] for x in items if x[key] is not None]
    return statistics.median(vals) if vals else None

def fmt_w(v, prec=2):
    return f"{v:.{prec}f} W" if v is not None else "n/a"

has_bat = bat_st == "Discharging"
hdr = "| Scenario | Backend | pkg | core | igpu | dram | psys |" + (" bat |" if has_bat else "") + " zterm CPU | cage CPU | vcsw/s | RSS |"
sep = "|---|---|---:|---:|---:|---:|---:|" + ("---:|" if has_bat else "") + "---:|---:|---:|---:|"
print(hdr)
print(sep)

for label, gen_mode, cfg_path in scenarios:
    res = {"shm": [], "gpu": []}
    for _ in range(runs):
        res["shm"].append(run_trial("shm", gen_mode, cfg_path))
        res["gpu"].append(run_trial("gpu", gen_mode, cfg_path))
    for backend in ("shm", "gpu"):
        xs = res[backend]
        cc = med(xs, "comp_cpu")
        cc_s = f"{cc:.1f}%" if cc is not None else "n/a"
        bat_col = f" {fmt_w(med(xs, 'bat'))} |" if has_bat else ""
        print(
            f"| `{label}` | `{backend}` | {fmt_w(med(xs, 'pkg'))} | {fmt_w(med(xs, 'core'))} | "
            f"{fmt_w(med(xs, 'igpu'))} | {fmt_w(med(xs, 'dram'))} | {fmt_w(med(xs, 'psys'))} |{bat_col} "
            f"{med(xs, 'cpu'):.1f}% | {cc_s} | {med(xs, 'vcsw'):.0f} | {med(xs, 'rss'):.1f} MiB |"
        )
EOF

if [[ "$LIVE" -eq 1 ]]; then
    python3 "$RUNNER" "$WORK" "$RUNS" "$DURATION" "$SETTLE" "$SCALE" "$ZTERM_BIN" 1
else
    export -n WAYLAND_DISPLAY 2>/dev/null || true
    unset WAYLAND_DISPLAY
    export WLR_BACKENDS=headless WLR_RENDERER=gles2 WLR_LIBINPUT_NO_DEVICES=1
    cage -s -- python3 "$RUNNER" "$WORK" "$RUNS" "$DURATION" "$SETTLE" "$SCALE" "$ZTERM_BIN" 0 2>/dev/null
fi
