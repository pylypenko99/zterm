#!/usr/bin/env python3
"""Long-running soak test harness for zterm (--server mode under headless cage).
Exercises continuous colored/UTF-8/OSC-8/OSC-133/OSC-0 log streaming, split/tab/window
open-close churn, interactive key-to-frame latency probes, and live config reloads
(including invalid-TOML resilience), tracking RSS, HWM, PSS, FD counts, zombies, and latency.
"""
from __future__ import annotations

import argparse
import csv
from datetime import datetime, timezone
import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
import time
from typing import Any

LOG_GEN_C = r"""
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
    int lps = argc > 1 ? atoi(argv[1]) : 300;
    if (lps < 1) lps = 1;
    long batch = 1;
    long period_ns = 1000000000L / lps;
    while (period_ns < 4000000L && batch < 64) {
        batch *= 2;
        period_ns = (1000000000L * batch) / lps;
    }
    struct timespec req = { period_ns / 1000000000L, period_ns % 1000000000L };
    char buf[8192];
    unsigned long seq = 0;
    for (;;) {
        size_t off = 0;
        for (long i = 0; i < batch; i++, seq++) {
            int n = snprintf(buf + off, sizeof(buf) - off,
                "\x1b[38;2;120;200;255m[%08lu]\x1b[0m INFO \x1b[32mпотік\x1b[0m "
                "\x1b]8;;https://soak.local/item/%lu\x1b\\#%lu\x1b]8;;\x1b\\ ok latency=0.42ms\r\n",
                seq, seq, seq);
            if (n > 0 && off + (size_t)n < sizeof(buf)) off += (size_t)n;
            if ((seq & 0xffUL) == 0) {
                n = snprintf(buf + off, sizeof(buf) - off, "\x1b]133;A\x07\x1b]133;D;0\x07\x1b]0;soak-%lu\x07", seq);
                if (n > 0 && off + (size_t)n < sizeof(buf)) off += (size_t)n;
            }
        }
        size_t woff = 0;
        while (woff < off) {
            ssize_t w = write(STDOUT_FILENO, buf + woff, off - woff);
            if (w <= 0) return 0;
            woff += (size_t)w;
        }
        nanosleep(&req, NULL);
    }
}
"""

CONFIG_VARIANTS = [
    # 0: baseline dark
    """[general]
live_config_reload = true

[terminal]
shell = "/bin/sh"

[scrolling]
history = 10000

[window]
opacity = 1.0
dynamic_padding = false
padding = { x = 4, y = 4 }

[font]
size = 11.25
thickness = 0.0
contrast = 1.0

[cursor.style]
blinking = "Off"

[modules.ligatures]
enabled = true
""",
    # 1: opacity + padding + contrast
    """[general]
live_config_reload = true

[terminal]
shell = "/bin/sh"

[scrolling]
history = 10000

[window]
opacity = 0.92
dynamic_padding = false
padding = { x = 6, y = 6 }

[font]
size = 11.25
thickness = 0.0
contrast = 1.25

[colors.primary]
background = "#141820"
foreground = "#dce2eb"

[cursor.style]
blinking = "Off"

[modules.ligatures]
enabled = true
""",
    # 2: font size + thickness + dynamic_padding
    """[general]
live_config_reload = true

[terminal]
shell = "/bin/sh"

[scrolling]
history = 10000

[window]
opacity = 1.0
dynamic_padding = true
padding = { x = 4, y = 4 }

[font]
size = 12.5
thickness = 0.3
contrast = 1.0

[cursor.style]
blinking = "Off"

[modules.ligatures]
enabled = true
""",
    # 3: ligatures off + back to 11.25
    """[general]
live_config_reload = true

[terminal]
shell = "/bin/sh"

[scrolling]
history = 10000

[window]
opacity = 1.0
dynamic_padding = false
padding = { x = 4, y = 4 }

[font]
size = 11.25
thickness = 0.0
contrast = 1.0

[cursor.style]
blinking = "Off"

[modules.ligatures]
enabled = false
""",
]

CSV_FIELDS = [
    "cycle",
    "elapsed_s",
    "alive",
    "wins",
    "tabs",
    "panes",
    "rss_mib",
    "hwm_mib",
    "pss_mib",
    "threads",
    "fds",
    "fd_ptmx",
    "fd_socket",
    "fd_eventfd",
    "fd_timerfd",
    "fd_inotify",
    "fd_memfd",
    "fd_other",
    "zombies",
    "cpu_pct",
    "lat_p50_us",
    "lat_p95_us",
    "lat_max_us",
    "lat_count",
    "reloads",
]


def parse_duration(s: str) -> float:
    m = re.fullmatch(r"\s*(\d+(?:\.\d+)?)\s*([smh]?)\s*", s)
    if not m:
        raise ValueError(f"Invalid duration: {s!r} (expected e.g. 180s, 30m, 4h)")
    val = float(m.group(1))
    unit = m.group(2)
    mult = {"": 1.0, "s": 1.0, "m": 60.0, "h": 3600.0}[unit]
    out = val * mult
    if out <= 0:
        raise ValueError(f"Duration must be positive: {s!r}")
    return out


def ols_slope(xs: list[float], ys: list[float]) -> float:
    n = len(xs)
    if n < 2:
        return 0.0
    mx = sum(xs) / n
    my = sum(ys) / n
    denom = sum((x - mx) ** 2 for x in xs)
    if denom == 0.0:
        return 0.0
    return sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / denom


def analyze_samples(
    samples: list[dict[str, Any]],
    max_fd_delta: int = 3,
    max_rss_growth_mib: float = 15.0,
    max_rss_slope_mib_hr: float = 20.0,
    warmup_frac: float = 0.25,
) -> dict[str, Any]:
    if not samples:
        return {"ok": False, "failures": ["no samples collected"], "summary": {}}

    failures: list[str] = []
    if any(not s.get("alive", False) for s in samples):
        failures.append("server process exited/became unresponsive during soak")

    zombies_max = max(int(s.get("zombies", 0)) for s in samples)
    if zombies_max > 0:
        failures.append(f"zombie child processes detected (max={zombies_max})")

    n = len(samples)
    if n >= 4:
        w = int(n * warmup_frac)
        w = min(w, n - 4)
        steady = samples[w:]
    else:
        steady = samples

    edge = max(1, min(3, len(steady) // 3 or 1))
    fd_start_med = statistics.median(float(s.get("fds", 0)) for s in steady[:edge])
    fd_end_med = statistics.median(float(s.get("fds", 0)) for s in steady[-edge:])
    fd_delta = fd_end_med - fd_start_med
    fd_max = max(int(s.get("fds", 0)) for s in steady)
    if fd_delta > max_fd_delta:
        failures.append(f"FD count grew by {fd_delta:+.1f} (start={fd_start_med:.1f}, end={fd_end_med:.1f}, limit=+{max_fd_delta})")

    rss_start_med = statistics.median(float(s.get("rss_mib", 0.0)) for s in steady[:edge])
    rss_end_med = statistics.median(float(s.get("rss_mib", 0.0)) for s in steady[-edge:])
    rss_net_delta = rss_end_med - rss_start_med
    rss_max = max(float(s.get("rss_mib", 0.0)) for s in samples)
    hwm_max = max(float(s.get("hwm_mib", 0.0)) for s in samples)
    xs_hr = [float(s.get("elapsed_s", 0.0)) / 3600.0 for s in steady]
    ys_rss = [float(s.get("rss_mib", 0.0)) for s in steady]
    rss_slope_hr = ols_slope(xs_hr, ys_rss)
    if rss_net_delta > max_rss_growth_mib and rss_slope_hr > max_rss_slope_mib_hr:
        failures.append(
            f"RSS grew persistently ({rss_start_med:.2f} -> {rss_end_med:.2f} MiB, "
            f"delta={rss_net_delta:+.2f} MiB, slope={rss_slope_hr:+.2f} MiB/hr)"
        )

    lat_s = [s for s in steady if s.get("lat_p50_us") is not None]
    lat_early = None
    lat_late = None
    lat_p95_late = None
    lat_max = None
    if len(lat_s) >= 2:
        ledge = max(1, min(3, len(lat_s) // 3 or 1))
        lat_early = statistics.median(float(s["lat_p50_us"]) for s in lat_s[:ledge])
        lat_late = statistics.median(float(s["lat_p50_us"]) for s in lat_s[-ledge:])
        lat_p95_late = statistics.median(float(s.get("lat_p95_us") or s["lat_p50_us"]) for s in lat_s[-ledge:])
        lat_max = max(float(s.get("lat_max_us") or s["lat_p50_us"]) for s in lat_s)
        lat_limit = max(lat_early * 1.6, lat_early + 600.0)
        if lat_late > lat_limit:
            failures.append(f"latency p50 degraded ({lat_early:.0f} -> {lat_late:.0f} us, limit={lat_limit:.0f} us)")
    elif lat_s:
        lat_early = float(lat_s[0]["lat_p50_us"])
        lat_late = lat_early
        lat_p95_late = float(lat_s[0].get("lat_p95_us") or lat_early)
        lat_max = float(lat_s[0].get("lat_max_us") or lat_early)

    summary = {
        "samples": len(samples),
        "steady_samples": len(steady),
        "duration_s": round(float(samples[-1].get("elapsed_s", 0.0)), 1),
        "total_cycles": int(samples[-1].get("cycle", len(samples))),
        "total_reloads": int(samples[-1].get("reloads", 0)),
        "fd_start_med": round(fd_start_med, 1),
        "fd_end_med": round(fd_end_med, 1),
        "fd_delta": round(fd_delta, 1),
        "fd_max": fd_max,
        "rss_start_med_mib": round(rss_start_med, 2),
        "rss_end_med_mib": round(rss_end_med, 2),
        "rss_net_delta_mib": round(rss_net_delta, 2),
        "rss_max_mib": round(rss_max, 2),
        "hwm_max_mib": round(hwm_max, 2),
        "rss_slope_mib_per_hr": round(rss_slope_hr, 2),
        "lat_p50_early_us": round(lat_early, 1) if lat_early is not None else None,
        "lat_p50_late_us": round(lat_late, 1) if lat_late is not None else None,
        "lat_p95_late_us": round(lat_p95_late, 1) if lat_p95_late is not None else None,
        "lat_max_us": round(lat_max, 1) if lat_max is not None else None,
        "zombies_max": zombies_max,
    }
    return {"ok": len(failures) == 0, "failures": failures, "summary": summary}


def print_report(res: dict[str, Any], log_rate_lps: int | None = None) -> None:
    s = res["summary"]
    if not s:
        print("Verdict: FAIL (no samples)")
        return
    dur_s = s["duration_s"]
    print()
    print("=== Soak Summary ===")
    print(f"Duration: {dur_s:.1f}s | Cycles: {s['total_cycles']} | Reloads: {s['total_reloads']} | Samples: {s['samples']} (steady={s['steady_samples']})")
    if log_rate_lps:
        print(f"Approx log lines streamed: ~{int(dur_s * log_rate_lps):,} ({log_rate_lps} lps)")
    print(
        f"Memory (MiB): RSS {s['rss_start_med_mib']:.2f} -> {s['rss_end_med_mib']:.2f} "
        f"(delta={s['rss_net_delta_mib']:+.2f}, slope={s['rss_slope_mib_per_hr']:+.2f} MiB/hr, "
        f"max={s['rss_max_mib']:.2f}, HWM={s['hwm_max_mib']:.2f})"
    )
    print(f"FDs: {s['fd_start_med']:.1f} -> {s['fd_end_med']:.1f} (delta={s['fd_delta']:+.1f}, max={s['fd_max']}) | Zombies max: {s['zombies_max']}")
    if s["lat_p50_early_us"] is not None:
        print(
            f"Latency (us): p50 {s['lat_p50_early_us']:.0f} -> {s['lat_p50_late_us']:.0f} "
            f"| p95 late={s['lat_p95_late_us']:.0f} | max={s['lat_max_us']:.0f}"
        )
    if res["ok"]:
        print("Verdict: PASS")
    else:
        print(f"Verdict: FAIL ({len(res['failures'])} issue(s)):")
        for f in res["failures"]:
            print(f"  - {f}")


DRIVER_CODE = r"""
import csv, json, os, re, subprocess, sys, time

(
    zterm, client_bin, log_gen, cfg_path, sock_path, srv_log,
    jsonl_path, csv_path, dur_s, iv_s, lps_s, variants_json, fields_json
) = sys.argv[1:14]

duration = float(dur_s)
interval = float(iv_s)
lps = int(lps_s)
variants = json.loads(variants_json)
csv_fields = json.loads(fields_json)
msg_cmd = [client_bin, "msg"] if client_bin else [zterm, "msg"]
clk = os.sysconf("SC_CLK_TCK")

def atomic_write(path, content):
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(content)
        f.flush()
    os.replace(tmp, path)

def run_msg(*args, timeout=10.0):
    return subprocess.run(msg_cmd + [f"--socket={sock_path}"] + list(args),
                          capture_output=True, text=True, timeout=timeout)

def wait_ls(pred, timeout=5.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        r = run_msg("ls")
        if r.returncode == 0 and pred(r.stdout):
            return r.stdout
        time.sleep(0.03)
    return ""

def parse_ls_counts(txt):
    wins = 0
    tabs = 0
    panes = 0
    for line in txt.splitlines():
        if line.startswith("win "):
            wins += 1
            mt = re.search(r"tabs=(\d+)", line)
            mp = re.search(r"panes=(\d+)", line)
            if mt: tabs += int(mt.group(1))
            if mp: panes += int(mp.group(1))
    return wins, tabs, panes

def count_zombies(ppid):
    z = 0
    try:
        for entry in os.listdir("/proc"):
            if not entry.isdigit(): continue
            try:
                st = open(f"/proc/{entry}/status").read()
            except OSError:
                continue
            mp = re.search(r"^PPid:\s+(\d+)", st, re.M)
            ms = re.search(r"^State:\s+(\S)", st, re.M)
            if mp and int(mp.group(1)) == ppid and ms and ms.group(1) == "Z":
                z += 1
    except OSError:
        pass
    return z

def read_telemetry(pid):
    rss_mib = hwm_mib = pss_mib = 0.0
    threads = 0
    try:
        st = open(f"/proc/{pid}/status").read()
        for line in st.splitlines():
            if line.startswith("VmRSS:"): rss_mib = int(line.split()[1]) / 1024.0
            elif line.startswith("VmHWM:"): hwm_mib = int(line.split()[1]) / 1024.0
            elif line.startswith("Threads:"): threads = int(line.split()[1])
    except OSError:
        pass
    try:
        sr = open(f"/proc/{pid}/smaps_rollup").read()
        for line in sr.splitlines():
            if line.startswith("Pss:"):
                pss_mib = int(line.split()[1]) / 1024.0
                break
    except OSError:
        pass
    cats = {"ptmx": 0, "socket": 0, "eventfd": 0, "timerfd": 0, "inotify": 0, "memfd": 0, "other": 0}
    fds = 0
    try:
        for name in os.listdir(f"/proc/{pid}/fd"):
            fds += 1
            try:
                tgt = os.readlink(f"/proc/{pid}/fd/{name}")
            except OSError:
                cats["other"] += 1
                continue
            if "ptmx" in tgt: cats["ptmx"] += 1
            elif tgt.startswith("socket:"): cats["socket"] += 1
            elif "eventfd" in tgt: cats["eventfd"] += 1
            elif "timerfd" in tgt: cats["timerfd"] += 1
            elif "inotify" in tgt: cats["inotify"] += 1
            elif "memfd" in tgt: cats["memfd"] += 1
            else: cats["other"] += 1
    except OSError:
        pass
    cpu_s = 0.0
    try:
        for tid in os.listdir(f"/proc/{pid}/task"):
            s = open(f"/proc/{pid}/task/{tid}/stat").read()
            rest = s[s.rfind(")") + 2:].split()
            cpu_s += (int(rest[11]) + int(rest[12])) / clk
    except OSError:
        pass
    return rss_mib, hwm_mib, pss_mib, threads, fds, cats, cpu_s

def read_new_latencies(path, offset):
    vals = []
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            f.seek(offset)
            chunk = f.read()
            new_off = f.tell()
        for m in re.finditer(r"zterm-latency:\s*(\d+)\s*us", chunk):
            vals.append(float(m.group(1)))
        return vals, new_off
    except OSError:
        return vals, offset

def pct(arr, p):
    s = sorted(arr)
    idx = ((len(s) - 1) * p) // 100
    return s[idx]

atomic_write(cfg_path, variants[0])
srv_err_f = open(srv_log, "w", encoding="utf-8")
srv = subprocess.Popen(
    [zterm, f"--server={sock_path}", f"--config={cfg_path}", "--latency-log"],
    stdout=subprocess.DEVNULL,
    stderr=srv_err_f,
)
try:
    for _ in range(100):
        if os.path.exists(sock_path):
            break
        time.sleep(0.02)

    if client_bin:
        w1 = subprocess.Popen([client_bin, f"--socket={sock_path}", "--", log_gen, str(lps)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        w1 = subprocess.Popen([zterm, f"--client={sock_path}", "--", log_gen, str(lps)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    wait_ls(lambda t: "win " in t, timeout=5.0)
    time.sleep(0.3)

    t0 = time.monotonic()
    prev_t = t0
    _, _, _, _, _, _, prev_cpu = read_telemetry(srv.pid)
    lat_off = 0
    reloads = 0
    cycle = 0

    jf = open(jsonl_path, "a", encoding="utf-8")
    cf = open(csv_path, "a", encoding="utf-8", newline="")
    writer = csv.DictWriter(cf, fieldnames=csv_fields)
    if cf.tell() == 0:
        writer.writeheader()
        cf.flush()

    while True:
        cycle += 1
        cycle_start = time.monotonic()
        alive = srv.poll() is None

        if alive:
            # 1. Split pane open/close
            split_dir = "horizontal" if cycle % 2 == 1 else "vertical"
            run_msg("split", split_dir)
            wait_ls(lambda t: "panes=2" in t, timeout=3.0)
            time.sleep(0.15)
            run_msg("close-pane")
            wait_ls(lambda t: "panes=1" in t, timeout=3.0)

            # 2. Tab open + interactive latency probes + tab close
            run_msg("new-tab", "--", "/bin/sh", "-c", "stty raw -echo; exec cat")
            wait_ls(lambda t: "tabs=2" in t, timeout=3.0)
            for _ in range(10):
                run_msg("send-text", "x")
                time.sleep(0.02)
            time.sleep(0.08)
            run_msg("close-pane")
            wait_ls(lambda t: "tabs=1" in t, timeout=3.0)

            # 3. Every 2nd cycle: transient secondary client window open/close
            if cycle % 2 == 0:
                if client_bin:
                    tc = subprocess.Popen([client_bin, f"--socket={sock_path}", "--", "/bin/sh", "-c", "seq 1 200; sleep 0.1"],
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                else:
                    tc = subprocess.Popen([zterm, f"--client={sock_path}", "--", "/bin/sh", "-c", "seq 1 200; sleep 0.1"],
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                tc.wait(timeout=10)
                wait_ls(lambda t: parse_ls_counts(t)[0] == 1, timeout=3.0)

            # 4. Atomic live config reload (including invalid TOML resilience every 5th cycle)
            mod = cycle % 5
            if mod == 4:
                atomic_write(cfg_path, "[[[broken toml syntax\n")
                time.sleep(0.12)
                alive = srv.poll() is None and run_msg("ls").returncode == 0
                atomic_write(cfg_path, variants[0])
                reloads += 1
            else:
                atomic_write(cfg_path, variants[mod])
                reloads += 1
            time.sleep(0.15)

        # Wait out remainder of sample interval so samples stay evenly spaced.
        rem = interval - (time.monotonic() - cycle_start)
        if rem > 0:
            time.sleep(rem)

        now = time.monotonic()
        elapsed_s = now - t0
        dt = max(1e-6, now - prev_t)
        alive = alive and (srv.poll() is None)
        wins = tabs = panes = 0
        if alive:
            ls_r = run_msg("ls")
            if ls_r.returncode == 0:
                wins, tabs, panes = parse_ls_counts(ls_r.stdout)
            else:
                alive = False

        rss_mib, hwm_mib, pss_mib, threads, fds, cats, cur_cpu = read_telemetry(srv.pid)
        cpu_pct = max(0.0, (cur_cpu - prev_cpu) / dt * 100.0)
        prev_cpu = cur_cpu
        prev_t = now
        zombies = count_zombies(srv.pid)
        lats, lat_off = read_new_latencies(srv_log, lat_off)
        lat_p50 = pct(lats, 50) if lats else None
        lat_p95 = pct(lats, 95) if lats else None
        lat_max = max(lats) if lats else None

        rec = {
            "cycle": cycle,
            "elapsed_s": round(elapsed_s, 2),
            "alive": alive,
            "wins": wins,
            "tabs": tabs,
            "panes": panes,
            "rss_mib": round(rss_mib, 3),
            "hwm_mib": round(hwm_mib, 3),
            "pss_mib": round(pss_mib, 3),
            "threads": threads,
            "fds": fds,
            "fd_ptmx": cats["ptmx"],
            "fd_socket": cats["socket"],
            "fd_eventfd": cats["eventfd"],
            "fd_timerfd": cats["timerfd"],
            "fd_inotify": cats["inotify"],
            "fd_memfd": cats["memfd"],
            "fd_other": cats["other"],
            "zombies": zombies,
            "cpu_pct": round(cpu_pct, 2),
            "lat_p50_us": round(lat_p50, 1) if lat_p50 is not None else None,
            "lat_p95_us": round(lat_p95, 1) if lat_p95 is not None else None,
            "lat_max_us": round(lat_max, 1) if lat_max is not None else None,
            "lat_count": len(lats),
            "reloads": reloads,
        }
        jf.write(json.dumps(rec, sort_keys=True) + "\n")
        jf.flush()
        writer.writerow(rec)
        cf.flush()

        lat_s = f"{lat_p50:.0f}/{lat_p95:.0f}us" if lat_p50 is not None else "n/a"
        print(
            f"[{elapsed_s:6.1f}s] c={cycle:3d} alive={int(alive)} win/tab/pane={wins}/{tabs}/{panes} "
            f"rss={rss_mib:5.2f}MiB hwm={hwm_mib:5.2f}MiB fds={fds:2d} z={zombies} cpu={cpu_pct:4.1f}% lat={lat_s}",
            flush=True,
        )
        if not alive or elapsed_s >= duration:
            break

    jf.close()
    cf.close()
    w1.terminate()
    try:
        w1.wait(timeout=5)
    except subprocess.TimeoutExpired:
        w1.kill()
        w1.wait()
finally:
    srv.terminate()
    try:
        srv.wait(timeout=5)
    except subprocess.TimeoutExpired:
        srv.kill()
        srv.wait()
    srv_err_f.close()
"""


def parse_args(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Long-running soak test for zterm (--server mode).")
    p.add_argument("--duration", default="2h")
    p.add_argument("--sample-interval", default="15s")
    p.add_argument("--log-rate-lps", type=int, default=300)
    p.add_argument("--renderer", choices=("shm", "gpu"), default="shm")
    p.add_argument("--zterm", default="./zig-out/bin/zterm")
    p.add_argument("--client", default="./zig-out/bin/zterm-client")
    p.add_argument("--out-dir", default="./bench-results")
    p.add_argument("--max-fd-delta", type=int, default=3)
    p.add_argument("--max-rss-growth-mib", type=float, default=15.0)
    p.add_argument("--max-rss-slope-mib-hr", type=float, default=20.0)
    p.add_argument("--warmup-frac", type=float, default=0.25)
    p.add_argument("--analyze", default=None)
    return p.parse_args(argv)


def load_jsonl(path: str) -> list[dict[str, Any]]:
    rows = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    return rows


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    if args.analyze:
        samples = load_jsonl(args.analyze)
        res = analyze_samples(
            samples,
            max_fd_delta=args.max_fd_delta,
            max_rss_growth_mib=args.max_rss_growth_mib,
            max_rss_slope_mib_hr=args.max_rss_slope_mib_hr,
            warmup_frac=args.warmup_frac,
        )
        print_report(res)
        return 0 if res["ok"] else 1

    dur_s = parse_duration(args.duration)
    iv_s = parse_duration(args.sample_interval)
    zterm_bin = os.path.abspath(args.zterm)
    client_bin = os.path.abspath(args.client) if args.client and os.path.isfile(args.client) and os.access(args.client, os.X_OK) else ""

    os.makedirs(args.out_dir, exist_ok=True)
    ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    jsonl_path = os.path.abspath(os.path.join(args.out_dir, f"soak-{ts}.jsonl"))
    csv_path = os.path.abspath(os.path.join(args.out_dir, f"soak-{ts}.csv"))

    with tempfile.TemporaryDirectory(prefix="zterm-soak-") as work:
        gen_c = os.path.join(work, "log_gen.c")
        gen_bin = os.path.join(work, "log_gen")
        with open(gen_c, "w", encoding="utf-8") as f:
            f.write(LOG_GEN_C)
        subprocess.run(["gcc", "-O2", gen_c, "-o", gen_bin], check=True)

        driver = os.path.join(work, "driver.py")
        with open(driver, "w", encoding="utf-8") as f:
            f.write(DRIVER_CODE)

        cfg_path = os.path.join(work, "zterm.toml")
        sock_path = os.path.join(work, "soak.sock")
        srv_log = os.path.join(work, "server.log")

        env = dict(os.environ)
        env.pop("WAYLAND_DISPLAY", None)
        env.update({
            "WLR_BACKENDS": "headless",
            "WLR_RENDERER": "gles2" if args.renderer == "gpu" else "pixman",
            "WLR_LIBINPUT_NO_DEVICES": "1",
        })
        print(f"Starting soak: duration={dur_s:.0f}s interval={iv_s:.1f}s lps={args.log_rate_lps} renderer={args.renderer}", flush=True)
        print(f"Logs: {jsonl_path}", flush=True)
        subprocess.run(
            [
                "cage", "-s", "--", "python3", driver,
                zterm_bin, client_bin, gen_bin, cfg_path, sock_path, srv_log,
                jsonl_path, csv_path, str(dur_s), str(iv_s), str(args.log_rate_lps),
                json.dumps(CONFIG_VARIANTS), json.dumps(CSV_FIELDS),
            ],
            env=env,
            timeout=dur_s + 120.0,
        )

    samples = load_jsonl(jsonl_path)
    res = analyze_samples(
        samples,
        max_fd_delta=args.max_fd_delta,
        max_rss_growth_mib=args.max_rss_growth_mib,
        max_rss_slope_mib_hr=args.max_rss_slope_mib_hr,
        warmup_frac=args.warmup_frac,
    )
    print_report(res, log_rate_lps=args.log_rate_lps)
    return 0 if res["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
