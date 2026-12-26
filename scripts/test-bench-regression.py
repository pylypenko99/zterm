#!/usr/bin/env python3
"""Unit tests for scripts/bench-regression.py (thresholds, noise floor, env warnings, history, CLI)."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(__file__), "bench-regression.py")
spec = importlib.util.spec_from_file_location("bench_regression", SCRIPT)
br = importlib.util.module_from_spec(spec)
spec.loader.exec_module(br)


def make_rec(overrides=None, env_overrides=None):
    env = {
        "timestamp_utc": "2026-12-26T15:00:00+00:00",
        "git_commit": "abc1234",
        "git_branch": "main",
        "git_dirty": False,
        "cpu_model": "Intel(R) Core(TM) i7-8550U CPU @ 1.80GHz",
        "power_source": "AC (Full)",
        "cpu_governor": "powersave",
        "scale": "1.0",
        "kernel": "Linux 6.12.0",
    }
    if env_overrides:
        env.update(env_overrides)
    metrics = {
        "core.ascii_mib_s": br.summarize_metric([400.0, 405.0, 398.0], "MiB/s", "higher"),
        "e2e.short_mib_s": br.summarize_metric([11.0, 10.8, 11.1], "MiB/s", "higher"),
        "e2e.short_cpu_s": br.summarize_metric([0.60, 0.62, 0.59], "s", "lower"),
        "latency.p50_us": br.summarize_metric([780.0, 800.0, 790.0], "us", "lower"),
        "latency.p95_us": br.summarize_metric([900.0, 920.0, 910.0], "us", "lower"),
        "startup.standalone_warm_child_ms": br.summarize_metric([3.05, 3.00, 3.10], "ms", "lower"),
        "startup.zterm_client_child_ms": br.summarize_metric([1.48, 1.45, 1.52], "ms", "lower"),
        "memory.idle_shm_peak_mib": br.summarize_metric([15.5, 15.4, 15.6], "MiB", "lower"),
    }
    if overrides:
        for k, (val, unit, direction) in overrides.items():
            metrics[k] = br.summarize_metric([val], unit, direction)
    return {"schema_version": 1, "env": env, "metrics": metrics}


class TestBenchRegression(unittest.TestCase):
    def test_pass_within_relative_and_abs_floor(self):
        base = make_rec()
        # zterm_client +28% (+0.42 ms < 0.8 ms abs floor) must PASS.
        # core.ascii -10% (< 15%) must PASS.
        curr = make_rec({
            "core.ascii_mib_s": (360.0, "MiB/s", "higher"),
            "startup.zterm_client_child_ms": (1.90, "ms", "lower"),
            "latency.p50_us": (950.0, "us", "lower"),
        })
        res = br.compare_records(curr, base)
        self.assertTrue(res["ok"], res["failures"])
        self.assertEqual(res["warnings"], [])

    def test_fail_on_throughput_drop(self):
        base = make_rec()
        curr = make_rec({
            "core.ascii_mib_s": (320.0, "MiB/s", "higher"),
            "e2e.short_mib_s": (8.25, "MiB/s", "higher"),
        })
        res = br.compare_records(curr, base)
        self.assertFalse(res["ok"])
        failed_names = {f.split(":")[0] for f in res["failures"]}
        self.assertIn("core.ascii_mib_s", failed_names)
        self.assertIn("e2e.short_mib_s", failed_names)

    def test_fail_on_latency_startup_memory_regressions(self):
        base = make_rec()
        curr = make_rec({
            "latency.p50_us": (1140.0, "us", "lower"),
            "startup.standalone_warm_child_ms": (4.50, "ms", "lower"),
            "memory.idle_shm_peak_mib": (21.0, "MiB", "lower"),
        })
        res = br.compare_records(curr, base)
        self.assertFalse(res["ok"])
        failed_names = {f.split(":")[0] for f in res["failures"]}
        self.assertEqual(
            failed_names,
            {"latency.p50_us", "startup.standalone_warm_child_ms", "memory.idle_shm_peak_mib"},
        )

    def test_env_drift_warnings(self):
        base = make_rec()
        curr = make_rec(env_overrides={
            "cpu_model": "Other CPU",
            "power_source": "Battery (Discharging)",
            "scale": "1.25",
        })
        res = br.compare_records(curr, base)
        self.assertTrue(res["ok"])
        joined = "\n".join(res["warnings"])
        self.assertIn("cpu_model", joined)
        self.assertIn("power_source", joined)
        self.assertIn("scale", joined)

    def test_cli_check_only_and_history_report(self):
        with tempfile.TemporaryDirectory(prefix="zterm-reg-test-") as d:
            base_p = os.path.join(d, "baseline.json")
            good_p = os.path.join(d, "good.json")
            bad_p = os.path.join(d, "bad.json")
            hist_p = os.path.join(d, "history.jsonl")

            base = make_rec()
            good = make_rec({"core.ascii_mib_s": (395.0, "MiB/s", "higher")})
            bad = make_rec({"memory.idle_shm_peak_mib": (25.0, "MiB", "lower")})
            for path, obj in ((base_p, base), (good_p, good), (bad_p, bad)):
                with open(path, "w", encoding="utf-8") as f:
                    json.dump(obj, f)

            r_ok = subprocess.run(
                [sys.executable, SCRIPT, "--check-only", good_p, "--compare", base_p],
                capture_output=True, text=True,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertIn("Verdict: PASS", r_ok.stdout)

            r_fail = subprocess.run(
                [sys.executable, SCRIPT, "--check-only", bad_p, "--compare", base_p],
                capture_output=True, text=True,
            )
            self.assertEqual(r_fail.returncode, 1, r_fail.stdout + r_fail.stderr)
            self.assertIn("Verdict: FAIL", r_fail.stdout)

            with open(hist_p, "w", encoding="utf-8") as f:
                for idx, obj in enumerate((base, good, bad)):
                    obj["env"]["git_commit"] = f"c{idx}"
                    f.write(json.dumps(obj) + "\n")

            r_hist = subprocess.run(
                [sys.executable, SCRIPT, "--results-dir", d, "--history-report", "3"],
                capture_output=True, text=True,
            )
            self.assertEqual(r_hist.returncode, 0, r_hist.stderr)
            self.assertIn("`c0`", r_hist.stdout)
            self.assertIn("`c1`", r_hist.stdout)
            self.assertIn("`c2`", r_hist.stdout)
            self.assertIn("400.00 MiB/s", r_hist.stdout)


if __name__ == "__main__":
    unittest.main()
