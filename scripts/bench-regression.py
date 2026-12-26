#!/usr/bin/env python3
"""Automated regression suite for zterm: throughput, latency, startup, and peak memory.
Stores repeated runs with full environment metadata in JSONL history.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import math
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from typing import Any

DEFAULT_THRESHOLDS: dict[str, dict[str, float]] = {
    "core.": {"direction": 1, "rel": 0.15, "abs": 0.0},
    "e2e.ascii_mib_s": {"direction": 1, "rel": 0.18, "abs": 0.0},
    "e2e.short_mib_s": {"direction": 1, "rel": 0.18, "abs": 0.0},
    "e2e.short_cpu_s": {"direction": -1, "rel": 0.25, "abs": 0.15},
    "latency.p50_us": {"direction": -1, "rel": 0.25, "abs": 200.0},
    "latency.p95_us": {"direction": -1, "rel": 0.35, "abs": 400.0},
    "startup.": {"direction": -1, "rel": 0.25, "abs": 0.8},
    "memory.": {"direction": -1, "rel": 0.15, "abs": 3.0},
}

ENV_DRIFT_KEYS = ("cpu_model", "power_source", "cpu_governor", "scale", "kernel")

CORE_MAP = {
    "ascii lines": "core.ascii_mib_s",
    "short lines": "core.short_mib_s",
    "sgr colours": "core.sgr_mib_s",
    "cyrillic": "core.cyrillic_mib_s",
    "cjk": "core.cjk_mib_s",
    "cursor moves": "core.cursor_mib_s",
    "scroll region": "core.scroll_region_mib_s",
}

FEEDER_C = r"""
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
"""

STAMP_C = r"""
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
"""


def read_str(path: str) -> str:
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def cmd_out(argv: list[str], timeout: float = 5.0) -> str:
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return (p.stdout or p.stderr).strip() if p.returncode == 0 else ""
    except Exception:
        return ""


def detect_power_source() -> str:
    ps_dir = "/sys/class/power_supply"
    try:
        entries = sorted(os.listdir(ps_dir))
    except OSError:
        return "unknown"
    bat_status = ""
    ac_online = ""
    for e in entries:
        t = read_str(os.path.join(ps_dir, e, "type"))
        if t == "Battery" and not bat_status:
            bat_status = read_str(os.path.join(ps_dir, e, "status"))
        elif t == "Mains" and not ac_online:
            ac_online = read_str(os.path.join(ps_dir, e, "online"))
    if bat_status == "Discharging":
        return "Battery (Discharging)"
    if ac_online == "1":
        return f"AC ({bat_status or 'online'})"
    if bat_status:
        return f"Battery ({bat_status})"
    return "unknown"


def detect_gpu_renderer() -> str:
    if shutil.which("cage"):
        try:
            env = dict(os.environ)
            env.pop("WAYLAND_DISPLAY", None)
            env.update({"WLR_BACKENDS": "headless", "WLR_RENDERER": "gles2", "WLR_LIBINPUT_NO_DEVICES": "1"})
            p = subprocess.run(["cage", "-s", "--", "true"], env=env, capture_output=True, text=True, timeout=10)
            for line in p.stderr.splitlines():
                if "GL renderer:" in line:
                    return line.split("GL renderer:", 1)[1].strip()
        except Exception:
            pass
    try:
        for name in sorted(os.listdir("/sys/class/drm")):
            if re.match(r"^card\d+$", name):
                uevent = read_str(f"/sys/class/drm/{name}/device/uevent")
                for line in uevent.splitlines():
                    if line.startswith("DRIVER="):
                        return line.split("=", 1)[1].strip()
    except OSError:
        pass
    return "unknown"


def collect_env(params: dict[str, Any], scale: str) -> dict[str, Any]:
    cpu_model = "unknown"
    for line in read_str("/proc/cpuinfo").splitlines():
        if line.startswith("model name"):
            cpu_model = line.split(":", 1)[1].strip()
            break
    os_release = "unknown"
    for line in read_str("/etc/os-release").splitlines():
        if line.startswith("PRETTY_NAME="):
            os_release = line.split("=", 1)[1].strip().strip('"')
            break
    mem_total_mib = 0.0
    for line in read_str("/proc/meminfo").splitlines():
        if line.startswith("MemTotal:"):
            parts = line.split()
            if len(parts) >= 2:
                mem_total_mib = round(int(parts[1]) / 1024.0, 1)
            break
    git_dirty_out = cmd_out(["git", "status", "--porcelain"])
    return {
        "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "git_commit": cmd_out(["git", "rev-parse", "--short", "HEAD"]) or "unknown",
        "git_branch": cmd_out(["git", "rev-parse", "--abbrev-ref", "HEAD"]) or "unknown",
        "git_dirty": bool(git_dirty_out),
        "hostname": platform.node() or "unknown",
        "kernel": f"{platform.system()} {platform.release()}",
        "arch": platform.machine() or "unknown",
        "os_release": os_release,
        "cpu_model": cpu_model,
        "cpu_cores": os.cpu_count() or 0,
        "cpu_governor": read_str("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor") or "unknown",
        "mem_total_mib": mem_total_mib,
        "gpu_renderer": detect_gpu_renderer(),
        "power_source": detect_power_source(),
        "zig_version": cmd_out(["zig", "version"]) or "unknown",
        "compositor": cmd_out(["cage", "-v"]) or "unknown",
        "scale": scale,
        "params": params,
    }


def summarize_metric(samples: list[float], unit: str, direction: str) -> dict[str, Any]:
    vals = [float(v) for v in samples]
    stdev = statistics.stdev(vals) if len(vals) >= 2 else 0.0
    return {
        "unit": unit,
        "direction": direction,
        "median": round(statistics.median(vals), 4),
        "min": round(min(vals), 4),
        "max": round(max(vals), 4),
        "stdev": round(stdev, 4),
        "samples": [round(v, 4) for v in vals],
    }


def _match_threshold(metric: str, thresholds: dict[str, dict[str, float]]) -> dict[str, float] | None:
    if metric in thresholds:
        return thresholds[metric]
    best_key = ""
    for k in thresholds:
        if k.endswith(".") and metric.startswith(k) and len(k) > len(best_key):
            best_key = k
    return thresholds.get(best_key)


def compare_records(
    curr: dict[str, Any],
    base: dict[str, Any],
    thresholds: dict[str, dict[str, float]] | None = None,
) -> dict[str, Any]:
    rules = dict(DEFAULT_THRESHOLDS)
    if thresholds:
        rules.update(thresholds)

    warnings: list[str] = []
    c_env = curr.get("env", {})
    b_env = base.get("env", {})
    for k in ENV_DRIFT_KEYS:
        cv = c_env.get(k)
        bv = b_env.get(k)
        if cv is not None and bv is not None and str(cv) != str(bv):
            warnings.append(f"env drift: {k} changed ({bv!r} -> {cv!r})")

    results: list[dict[str, Any]] = []
    failures: list[str] = []
    c_metrics = curr.get("metrics", {})
    b_metrics = base.get("metrics", {})

    for name in sorted(c_metrics.keys()):
        if name not in b_metrics:
            continue
        cm = c_metrics[name]
        bm = b_metrics[name]
        cv = float(cm["median"])
        bv = float(bm["median"])
        unit = cm.get("unit", bm.get("unit", ""))
        direction = cm.get("direction", bm.get("direction", "lower"))
        rule = _match_threshold(name, rules) or {
            "direction": 1 if direction == "higher" else -1,
            "rel": 0.20,
            "abs": 0.0,
        }
        rel = float(rule["rel"])
        abs_floor = float(rule.get("abs", 0.0))
        pct = ((cv - bv) / bv * 100.0) if bv != 0 else 0.0
        delta = cv - bv

        if direction == "higher":
            limit = min(bv * (1.0 - rel), bv - abs_floor) if abs_floor > 0 else bv * (1.0 - rel)
            ok = cv >= limit
        else:
            limit = max(bv * (1.0 + rel), bv + abs_floor) if abs_floor > 0 else bv * (1.0 + rel)
            ok = cv <= limit

        entry = {
            "metric": name,
            "unit": unit,
            "direction": direction,
            "base": bv,
            "curr": cv,
            "delta": round(delta, 4),
            "pct": round(pct, 2),
            "limit": round(limit, 4),
            "ok": ok,
        }
        results.append(entry)
        if not ok:
            failures.append(f"{name}: {bv:.2f} -> {cv:.2f} {unit} ({pct:+.1f}%, limit {limit:.2f})")

    return {
        "ok": len(failures) == 0,
        "warnings": warnings,
        "failures": failures,
        "results": results,
    }


def _read_vmhwm_mib(pid: int) -> float | None:
    try:
        for line in open(f"/proc/{pid}/status", encoding="utf-8", errors="replace"):
            if line.startswith("VmHWM:"):
                return int(line.split()[1]) / 1024.0
    except Exception:
        pass
    return None


def _run_in_cage(cmd: list[str], renderer: str = "pixman", scale: str = "1.0", work: str = "", timeout: float = 120.0) -> subprocess.CompletedProcess[str]:
    env = dict(os.environ)
    env.pop("WAYLAND_DISPLAY", None)
    env.update({
        "WLR_BACKENDS": "headless",
        "WLR_RENDERER": renderer,
        "WLR_LIBINPUT_NO_DEVICES": "1",
    })
    if scale and scale != "1.0":
        sh_path = os.path.join(work, f"cage_wrap_{time.monotonic_ns()}.sh")
        with open(sh_path, "w", encoding="utf-8") as f:
            f.write("#!/bin/sh\n")
            f.write(f"wlr-randr --output HEADLESS-1 --scale {scale} 2>/dev/null || true\n")
            quoted = " ".join("'" + x.replace("'", "'\\''") + "'" for x in cmd)
            f.write(f"exec {quoted}\n")
        os.chmod(sh_path, 0o755)
        full = ["cage", "-s", "--", sh_path]
    else:
        full = ["cage", "-s", "--"] + cmd
    return subprocess.run(full, env=env, capture_output=True, text=True, timeout=timeout)


def _compile_helpers(work: str) -> tuple[str, str]:
    feeder_c = os.path.join(work, "feeder.c")
    feeder_bin = os.path.join(work, "feeder")
    with open(feeder_c, "w", encoding="utf-8") as f:
        f.write(FEEDER_C)
    subprocess.run(["gcc", "-O2", feeder_c, "-o", feeder_bin], check=True)

    stamp_c = os.path.join(work, "stamp.c")
    stamp_bin = os.path.join(work, "stamp")
    with open(stamp_c, "w", encoding="utf-8") as f:
        f.write(STAMP_C)
    subprocess.run(["gcc", "-O2", stamp_c, "-o", stamp_bin], check=True)
    return feeder_bin, stamp_bin


def run_core_suite(bench_bin: str, runs: int) -> dict[str, dict[str, Any]]:
    raw: dict[str, list[float]] = {v: [] for v in CORE_MAP.values()}
    for _ in range(runs):
        p = subprocess.run([bench_bin], capture_output=True, text=True, timeout=60, check=True)
        txt = p.stdout + "\n" + p.stderr
        for label, key in CORE_MAP.items():
            m = re.search(rf"^{re.escape(label)}\s+(\d+(?:\.\d+)?)\s+MiB/s", txt, re.M)
            if m:
                raw[key].append(float(m.group(1)))
    return {k: summarize_metric(v, "MiB/s", "higher") for k, v in raw.items() if v}


def run_e2e_suite(zterm_bin: str, feeder_bin: str, work: str, e2e_mb: int, runs: int, scale: str) -> dict[str, dict[str, Any]]:
    target = e2e_mb * 1024 * 1024
    payloads = {
        "ascii": b"The quick brown fox jumps over the lazy dog, then runs back again 0123456789\r\n",
        "short": b"y\r\n",
    }
    pdir = os.path.join(work, "payloads")
    os.makedirs(pdir, exist_ok=True)
    ppaths = {}
    for name, unit in payloads.items():
        path = os.path.join(pdir, f"{name}.bin")
        with open(path, "wb") as f:
            f.write((unit * (target // len(unit) + 1))[:target])
        ppaths[name] = path

    driver = os.path.join(work, "e2e_driver.py")
    out_json = os.path.join(work, "e2e_out.json")
    with open(driver, "w", encoding="utf-8") as f:
        f.write(r"""
import glob, json, os, subprocess, sys, time
zterm, feeder, out_json, runs_s, ascii_p, short_p, blog = sys.argv[1:8]
runs = int(runs_s)
clk = os.sysconf("SC_CLK_TCK")

def measure(payload_path):
    if os.path.exists(blog): os.unlink(blog)
    cmd = [zterm, "-W", "120x32", "--", "sh", "-c", f"'{feeder}' '{payload_path}' 2>'{blog}'"]
    pid = os.fork()
    if pid == 0:
        devnull = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull, 1)
        os.dup2(devnull, 2)
        os.close(devnull)
        os.execvp(cmd[0], cmd)
    last_threads = {}
    while True:
        try:
            for p in glob.glob(f"/proc/{pid}/task/*/stat"):
                s = open(p).read()
                rest = s[s.rfind(")") + 2:].split()
                tid = os.path.basename(os.path.dirname(p))
                last_threads[tid] = (int(rest[11]) / clk, int(rest[12]) / clk)
        except Exception:
            pass
        wpid, _, _ = os.wait4(pid, os.WNOHANG)
        if wpid == pid:
            break
        time.sleep(0.01)
    cpu_tot = sum(u + s for u, s in last_threads.values())
    bparts = open(blog).read().strip().split()
    return float(bparts[3]), cpu_tot

res = {"ascii": [], "short": [], "short_cpu": []}
for _ in range(runs):
    mib_s, _ = measure(ascii_p)
    res["ascii"].append(mib_s)
    mib_s, cpu_s = measure(short_p)
    res["short"].append(mib_s)
    res["short_cpu"].append(cpu_s)
json.dump(res, open(out_json, "w"))
""")
    blog = os.path.join(work, "e2e.bench")
    _run_in_cage(
        ["python3", driver, zterm_bin, feeder_bin, out_json, str(runs), ppaths["ascii"], ppaths["short"], blog],
        renderer="pixman",
        scale=scale,
        work=work,
        timeout=180.0,
    )
    data = json.load(open(out_json, encoding="utf-8"))
    out: dict[str, dict[str, Any]] = {}
    if data.get("ascii"):
        out["e2e.ascii_mib_s"] = summarize_metric(data["ascii"], "MiB/s", "higher")
    if data.get("short"):
        out["e2e.short_mib_s"] = summarize_metric(data["short"], "MiB/s", "higher")
    if data.get("short_cpu"):
        out["e2e.short_cpu_s"] = summarize_metric(data["short_cpu"], "s", "lower")
    return out


def run_latency_suite(zterm_bin: str, client_bin: str | None, work: str, samples: int, runs: int, scale: str) -> dict[str, dict[str, Any]]:
    msg_cmd = [client_bin, "msg"] if client_bin else [zterm_bin, "msg"]
    driver = os.path.join(work, "lat_driver.py")
    out_json = os.path.join(work, "lat_out.json")
    with open(driver, "w", encoding="utf-8") as f:
        f.write(r"""
import json, os, re, subprocess, sys, time
zterm, work, out_json, samples_s, runs_s = sys.argv[1:6]
msg_cmd = sys.argv[6:]
samples = int(samples_s)
runs = int(runs_s)

p50s, p95s = [], []
for r in range(runs):
    sock = os.path.join(work, f"lat_{r}.sock")
    srv = subprocess.Popen([zterm, f"--server={sock}", "--latency-log"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(100):
            if os.path.exists(sock):
                break
            time.sleep(0.02)
        cli = subprocess.Popen([zterm, f"--client={sock}", "--", "/bin/sh", "-c", "stty raw -echo; exec cat"],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(100):
            ls = subprocess.run(msg_cmd + [f"--socket={sock}", "ls"], capture_output=True, text=True)
            if ls.returncode == 0 and "win " in ls.stdout:
                break
            time.sleep(0.02)
        for _ in range(samples):
            subprocess.run(msg_cmd + [f"--socket={sock}", "send-text", "x"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(0.025)
        time.sleep(0.1)
        lat = subprocess.run(msg_cmd + [f"--socket={sock}", "latency"], capture_output=True, text=True)
        txt = lat.stdout + "\n" + lat.stderr
        m50 = re.search(r"p50=(\d+)us", txt)
        m95 = re.search(r"p95=(\d+)us", txt)
        if m50: p50s.append(float(m50.group(1)))
        if m95: p95s.append(float(m95.group(1)))
        cli.terminate()
        cli.wait(timeout=5)
    finally:
        srv.terminate()
        srv.wait(timeout=5)
json.dump({"p50": p50s, "p95": p95s}, open(out_json, "w"))
""")
    _run_in_cage(
        ["python3", driver, zterm_bin, work, out_json, str(samples), str(runs)] + msg_cmd,
        renderer="pixman",
        scale=scale,
        work=work,
        timeout=180.0,
    )
    data = json.load(open(out_json, encoding="utf-8"))
    out: dict[str, dict[str, Any]] = {}
    if data.get("p50"):
        out["latency.p50_us"] = summarize_metric(data["p50"], "us", "lower")
    if data.get("p95"):
        out["latency.p95_us"] = summarize_metric(data["p95"], "us", "lower")
    return out


def run_startup_suite(zterm_bin: str, client_bin: str | None, stamp_bin: str, work: str, hold_ms: int, runs: int, scale: str) -> dict[str, dict[str, Any]]:
    driver = os.path.join(work, "start_driver.py")
    out_json = os.path.join(work, "start_out.json")
    with open(driver, "w", encoding="utf-8") as f:
        f.write(r"""
import json, os, re, subprocess, sys, time
zterm, client_bin, stamp, work, out_json, hold, runs_s = sys.argv[1:8]
runs = int(runs_s)
slog = os.path.join(work, "startup.log")

def parse_ff(path):
    if not os.path.exists(path):
        return None
    m = re.search(r"first_frame_ns=(\d+)", open(path).read())
    return int(m.group(1)) if m else None

def measure_batch(cmd_prefix, extra_env=None):
    env = dict(os.environ)
    if extra_env:
        env.update(extra_env)
    # Warmup
    if os.path.exists(slog): os.unlink(slog)
    subprocess.run(cmd_prefix + ["--", stamp, os.path.join(work, "warm"), hold],
                   env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    cs, ff = [], []
    for i in range(runs):
        ts = os.path.join(work, f"ts_{time.monotonic_ns()}_{i}")
        if os.path.exists(slog): os.unlink(slog)
        t0 = time.monotonic_ns()
        subprocess.run(cmd_prefix + ["--", stamp, ts, hold],
                       env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if os.path.exists(ts):
            cs.append((int(open(ts).read().strip()) - t0) / 1e6)
            os.unlink(ts)
        fns = parse_ff(slog)
        if fns is not None:
            ff.append((fns - t0) / 1e6)
    return cs, ff

out = {}
out["standalone_warm"] = measure_batch([zterm], {"ZTERM_STARTUP_LOG": slog})
out["standalone_cold"] = measure_batch([zterm], {"ZTERM_STARTUP_LOG": slog, "ZTERM_NO_FONT_CACHE": "1"})

sock = os.path.join(work, "start.sock")
senv = dict(os.environ)
senv["ZTERM_STARTUP_LOG"] = slog
srv = subprocess.Popen([zterm, f"--server={sock}"], env=senv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(200):
        if os.path.exists(sock):
            break
        time.sleep(0.005)
    out["server_client"] = measure_batch([zterm, f"--client={sock}"])
    if client_bin:
        out["zterm_client"] = measure_batch([client_bin, f"--socket={sock}"])
finally:
    srv.terminate()
    srv.wait(timeout=5)
json.dump(out, open(out_json, "w"))
""")
    _run_in_cage(
        ["python3", driver, zterm_bin, client_bin or "", stamp_bin, work, out_json, str(hold_ms), str(runs)],
        renderer="pixman",
        scale=scale,
        work=work,
        timeout=180.0,
    )
    data = json.load(open(out_json, encoding="utf-8"))
    out: dict[str, dict[str, Any]] = {}
    for key in ("standalone_warm", "standalone_cold", "server_client", "zterm_client"):
        if key not in data:
            continue
        cs, ff = data[key]
        if cs:
            out[f"startup.{key}_child_ms"] = summarize_metric(cs, "ms", "lower")
        if ff:
            out[f"startup.{key}_first_frame_ms"] = summarize_metric(ff, "ms", "lower")
    return out


def run_memory_suite(zterm_bin: str, client_bin: str | None, feeder_bin: str, work: str, e2e_mb: int, runs: int, scale: str) -> tuple[dict[str, dict[str, Any]], list[str]]:
    cfg = os.path.join(work, "mem.toml")
    with open(cfg, "w", encoding="utf-8") as f:
        f.write('[cursor.style]\nblinking = "Off"\n')

    # Generate unique-line payload to fill scrollback ring up to cap.
    sb_payload = os.path.join(work, "mem_scrollback.bin")
    target = e2e_mb * 1024 * 1024
    with open(sb_payload, "wb") as f:
        written = 0
        seq = 0
        while written < target:
            chunk = b"".join(
                f"[{seq + i:07d}] The quick brown fox jumps over the lazy dog 0123456789abcdef\r\n".encode("ascii")
                for i in range(1000)
            )
            seq += 1000
            take = min(len(chunk), target - written)
            f.write(chunk[:take])
            written += take

    msg_cmd = [client_bin, "msg"] if client_bin else [zterm_bin, "msg"]
    cli_prefix = [client_bin] if client_bin else [zterm_bin]

    driver = os.path.join(work, "mem_driver.py")
    out_pix = os.path.join(work, "mem_pix.json")
    with open(driver, "w", encoding="utf-8") as f:
        f.write(r"""
import json, os, subprocess, sys, time
mode, zterm, cfg, feeder, sb_payload, work, out_json, runs_s = sys.argv[1:9]
cli_bin = sys.argv[9]
runs = int(runs_s)

def vmhwm_mib(pid):
    try:
        for line in open(f"/proc/{pid}/status"):
            if line.startswith("VmHWM:"):
                return int(line.split()[1]) / 1024.0
    except Exception:
        pass
    return None

def wait_hwm(proc):
    hwm = vmhwm_mib(proc.pid)
    _, _, ru = os.wait4(proc.pid, 0)
    ru_mib = ru.ru_maxrss / 1024.0
    return max(hwm or 0.0, ru_mib)

if mode == "pixman":
    idle_shm, scroll_shm, srv5 = [], [], []
    for r in range(runs):
        p = subprocess.Popen([zterm, f"--config={cfg}", "--renderer=shm", "-W", "120x32", "--", "sleep", "2"],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(0.5)
        hwm = vmhwm_mib(p.pid)
        p.terminate()
        w = wait_hwm(p)
        idle_shm.append(hwm if hwm is not None else w)

        ps = subprocess.Popen([zterm, f"--config={cfg}", "--renderer=shm", "-W", "120x32", "--",
                               "sh", "-c", f"'{feeder}' '{sb_payload}' 2>/dev/null"],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        scroll_shm.append(wait_hwm(ps))

        sock = os.path.join(work, f"mem5_{r}.sock")
        srv = subprocess.Popen([zterm, f"--config={cfg}", f"--server={sock}"],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for _ in range(100):
                if os.path.exists(sock): break
                time.sleep(0.02)
            clis = []
            for _ in range(5):
                if cli_bin == zterm:
                    c = subprocess.Popen([zterm, f"--client={sock}", "--", "sleep", "10"],
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                else:
                    c = subprocess.Popen([cli_bin, f"--socket={sock}", "--", "sleep", "10"],
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                clis.append(c)
            for _ in range(100):
                ls = subprocess.run([cli_bin, "msg", f"--socket={sock}", "ls"], capture_output=True, text=True)
                if ls.returncode == 0 and ls.stdout.count("win ") >= 5:
                    break
                time.sleep(0.03)
            time.sleep(0.3)
            hwm5 = vmhwm_mib(srv.pid)
            for c in clis:
                c.terminate()
            for c in clis:
                c.wait(timeout=5)
            srv.terminate()
            w5 = wait_hwm(srv)
            srv5.append(hwm5 if hwm5 is not None else w5)
        except Exception:
            srv.terminate()
            srv.wait(timeout=5)
    json.dump({"idle_shm": idle_shm, "scroll_shm": scroll_shm, "srv5": srv5}, open(out_json, "w"))
else:
    idle_gpu = []
    fallback = False
    for _ in range(runs):
        p = subprocess.Popen([zterm, f"--config={cfg}", "--renderer=gpu", "-W", "120x32", "--", "sleep", "2"],
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        time.sleep(0.5)
        hwm = vmhwm_mib(p.pid)
        p.terminate()
        err = p.stderr.read().decode("utf-8", "replace")
        w = wait_hwm(p)
        if "falling back to wl_shm" in err:
            fallback = True
            break
        idle_gpu.append(hwm if hwm is not None else w)
    json.dump({"idle_gpu": idle_gpu, "fallback": fallback}, open(out_json, "w"))
""")
    del msg_cmd, cli_prefix
    eff_cli = client_bin if client_bin else zterm_bin
    _run_in_cage(
        ["python3", driver, "pixman", zterm_bin, cfg, feeder_bin, sb_payload, work, out_pix, str(runs), eff_cli],
        renderer="pixman",
        scale=scale,
        work=work,
        timeout=180.0,
    )
    data = json.load(open(out_pix, encoding="utf-8"))
    out: dict[str, dict[str, Any]] = {}
    warnings: list[str] = []
    if data.get("idle_shm"):
        out["memory.idle_shm_peak_mib"] = summarize_metric(data["idle_shm"], "MiB", "lower")
    if data.get("scroll_shm"):
        out["memory.scrollback_peak_mib"] = summarize_metric(data["scroll_shm"], "MiB", "lower")
    if data.get("srv5"):
        out["memory.server_5win_peak_mib"] = summarize_metric(data["srv5"], "MiB", "lower")

    out_gpu = os.path.join(work, "mem_gpu.json")
    try:
        _run_in_cage(
            ["python3", driver, "gles2", zterm_bin, cfg, feeder_bin, sb_payload, work, out_gpu, str(runs), eff_cli],
            renderer="gles2",
            scale=scale,
            work=work,
            timeout=120.0,
        )
        gdata = json.load(open(out_gpu, encoding="utf-8"))
        if gdata.get("fallback"):
            warnings.append("memory.idle_gpu_peak_mib skipped: EGL fell back to wl_shm")
        elif gdata.get("idle_gpu"):
            out["memory.idle_gpu_peak_mib"] = summarize_metric(gdata["idle_gpu"], "MiB", "lower")
    except Exception as e:
        warnings.append(f"memory.idle_gpu_peak_mib skipped: {e}")
    return out, warnings


def print_summary(record: dict[str, Any], cmp_res: dict[str, Any] | None, compare_label: str | None) -> None:
    env = record.get("env", {})
    print(f"zterm regression benchmark — {env.get('timestamp_utc', 'unknown')}")
    dirty = "*" if env.get("git_dirty") else ""
    print(
        f"Commit: {env.get('git_commit', '?')}{dirty} ({env.get('git_branch', '?')}) | "
        f"CPU: {env.get('cpu_model', '?')} ({env.get('cpu_cores', '?')}c, gov={env.get('cpu_governor', '?')})"
    )
    print(
        f"GPU: {env.get('gpu_renderer', '?')} | Power: {env.get('power_source', '?')} | "
        f"Kernel: {env.get('kernel', '?')} | Scale: {env.get('scale', '?')}"
    )
    print()

    by_metric = {r["metric"]: r for r in cmp_res["results"]} if cmp_res else {}
    if cmp_res and compare_label:
        print(f"| Metric | Value (median, min–max) | Baseline ({compare_label}) | Delta | Status |")
        print("|---|---:|---:|---:|---|")
    else:
        print("| Metric | Value (median, min–max) | Unit |")
        print("|---|---:|---|")

    for name in sorted(record["metrics"].keys()):
        m = record["metrics"][name]
        val_s = f"{m['median']:.2f} {m['unit']} ({m['min']:.2f}–{m['max']:.2f})"
        if cmp_res and compare_label:
            r = by_metric.get(name)
            if r:
                status = "PASS" if r["ok"] else "FAIL"
                print(f"| `{name}` | {val_s} | {r['base']:.2f} {r['unit']} | {r['pct']:+.1f}% | {status} |")
            else:
                print(f"| `{name}` | {val_s} | n/a | — | NEW |")
        else:
            print(f"| `{name}` | {val_s} | {m['unit']} |")

    if cmp_res:
        print()
        for w in cmp_res["warnings"]:
            print(f"[WARN] {w}")
        if cmp_res["ok"]:
            print("Verdict: PASS (no regressions detected)")
        else:
            print(f"Verdict: FAIL ({len(cmp_res['failures'])} regression(s) detected):")
            for f in cmp_res["failures"]:
                print(f"  - {f}")


def print_history_report(history_path: str, limit: int) -> int:
    if not os.path.exists(history_path):
        print(f"No history file found at {history_path}")
        return 0
    records = []
    with open(history_path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                records.append(json.loads(line))
    tail = records[-limit:] if limit > 0 else records
    print(f"| Timestamp (UTC) | Commit | Power | Core ASCII | E2E Short | Lat p50 | Start warm | Idle SHM |")
    print("|---|---|---|---:|---:|---:|---:|---:|")
    for rec in tail:
        e = rec.get("env", {})
        m = rec.get("metrics", {})
        def g(k: str, unit: str) -> str:
            return f"{m[k]['median']:.2f} {unit}" if k in m else "n/a"
        dirty = "*" if e.get("git_dirty") else ""
        print(
            f"| {e.get('timestamp_utc', '?')} | `{e.get('git_commit', '?')}{dirty}` | {e.get('power_source', '?')} | "
            f"{g('core.ascii_mib_s', 'MiB/s')} | {g('e2e.short_mib_s', 'MiB/s')} | {g('latency.p50_us', 'us')} | "
            f"{g('startup.standalone_warm_child_ms', 'ms')} | {g('memory.idle_shm_peak_mib', 'MiB')} |"
        )
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Automated zterm performance & memory regression suite.")
    p.add_argument("--runs", type=int, default=3)
    p.add_argument("--suites", default="core,e2e,latency,startup,memory")
    p.add_argument("--e2e-mb", type=int, default=8)
    p.add_argument("--latency-samples", type=int, default=40)
    p.add_argument("--startup-hold-ms", type=int, default=40)
    p.add_argument("--scale", default="1.0")
    p.add_argument("--zterm", default="./zig-out/bin/zterm")
    p.add_argument("--client", default="./zig-out/bin/zterm-client")
    p.add_argument("--bench", default="./zig-out/bin/zterm-bench")
    p.add_argument("--results-dir", default="./bench-results")
    p.add_argument("--save-baseline", nargs="?", const="", default=None)
    p.add_argument("--compare", default=None)
    p.add_argument("--thresholds", default=None)
    p.add_argument("--check-only", default=None)
    p.add_argument("--history-report", nargs="?", type=int, const=10, default=None)
    p.add_argument("--no-save", action="store_true")
    return p.parse_args(argv)


def _load_previous_record(history_path: str) -> dict[str, Any] | None:
    if not os.path.exists(history_path):
        return None
    last = None
    with open(history_path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                last = json.loads(line)
    return last


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    results_dir = args.results_dir
    history_path = os.path.join(results_dir, "history.jsonl")
    latest_path = os.path.join(results_dir, "latest.json")
    default_baseline = os.path.join(results_dir, "baseline.json")

    if args.history_report is not None:
        return print_history_report(history_path, args.history_report)

    custom_thresholds = None
    if args.thresholds:
        with open(args.thresholds, encoding="utf-8") as f:
            custom_thresholds = json.load(f)

    if args.check_only:
        with open(args.check_only, encoding="utf-8") as f:
            curr = json.load(f)
        cmp_path = args.compare if args.compare and args.compare != "prev" else default_baseline
        if args.compare == "prev":
            base = _load_previous_record(history_path)
            cmp_label = "prev"
        else:
            with open(cmp_path, encoding="utf-8") as f:
                base = json.load(f)
            cmp_label = os.path.basename(cmp_path)
        if base is None:
            print("No baseline record found to compare against.", file=sys.stderr)
            return 1
        cmp_res = compare_records(curr, base, custom_thresholds)
        print_summary(curr, cmp_res, cmp_label)
        return 0 if cmp_res["ok"] else 1

    suites = (
        ["core", "e2e", "latency", "startup", "memory"]
        if args.suites == "all"
        else [s.strip() for s in args.suites.split(",") if s.strip()]
    )
    runs = max(1, args.runs)
    zterm_bin = os.path.abspath(args.zterm)
    client_bin = os.path.abspath(args.client) if args.client and os.path.isfile(args.client) and os.access(args.client, os.X_OK) else None
    bench_bin = os.path.abspath(args.bench)

    # Resolve comparison target BEFORE appending the new record to history.jsonl.
    base_record = None
    compare_label = None
    if args.compare == "prev":
        base_record = _load_previous_record(history_path)
        compare_label = "prev"
    elif args.compare:
        with open(args.compare, encoding="utf-8") as f:
            base_record = json.load(f)
        compare_label = os.path.basename(args.compare)
    elif args.save_baseline is None and os.path.exists(default_baseline):
        with open(default_baseline, encoding="utf-8") as f:
            base_record = json.load(f)
        compare_label = os.path.basename(default_baseline)

    params = {
        "runs": runs,
        "suites": suites,
        "e2e_mb": args.e2e_mb,
        "latency_samples": args.latency_samples,
        "startup_hold_ms": args.startup_hold_ms,
    }
    env = collect_env(params, args.scale)
    metrics: dict[str, dict[str, Any]] = {}
    extra_warnings: list[str] = []

    with tempfile.TemporaryDirectory(prefix="zterm-regression-") as work:
        feeder_bin, stamp_bin = _compile_helpers(work)
        if "core" in suites:
            metrics.update(run_core_suite(bench_bin, runs))
        if "e2e" in suites:
            metrics.update(run_e2e_suite(zterm_bin, feeder_bin, work, args.e2e_mb, runs, args.scale))
        if "latency" in suites:
            metrics.update(run_latency_suite(zterm_bin, client_bin, work, args.latency_samples, runs, args.scale))
        if "startup" in suites:
            metrics.update(run_startup_suite(zterm_bin, client_bin, stamp_bin, work, args.startup_hold_ms, runs, args.scale))
        if "memory" in suites:
            mem_metrics, mem_warns = run_memory_suite(zterm_bin, client_bin, feeder_bin, work, args.e2e_mb, runs, args.scale)
            metrics.update(mem_metrics)
            extra_warnings.extend(mem_warns)

    record = {
        "schema_version": 1,
        "env": env,
        "metrics": metrics,
    }

    if not args.no_save:
        os.makedirs(results_dir, exist_ok=True)
        with open(history_path, "a", encoding="utf-8") as f:
            f.write(json.dumps(record, sort_keys=True) + "\n")
        with open(latest_path, "w", encoding="utf-8") as f:
            json.dump(record, f, indent=2, sort_keys=True)
            f.write("\n")

    if args.save_baseline is not None:
        bpath = args.save_baseline if args.save_baseline else default_baseline
        os.makedirs(os.path.dirname(os.path.abspath(bpath)), exist_ok=True)
        with open(bpath, "w", encoding="utf-8") as f:
            json.dump(record, f, indent=2, sort_keys=True)
            f.write("\n")
        print(f"Saved baseline: {bpath}")

    cmp_res = None
    if base_record is not None:
        cmp_res = compare_records(record, base_record, custom_thresholds)
        cmp_res["warnings"].extend(extra_warnings)
    elif extra_warnings:
        for w in extra_warnings:
            print(f"[WARN] {w}")

    print_summary(record, cmp_res, compare_label)
    if cmp_res is not None and not cmp_res["ok"]:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
