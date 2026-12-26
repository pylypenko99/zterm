#!/usr/bin/env python3
"""Unit tests for scripts/soak-test.py (duration parsing, leak detection, --analyze CLI)."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(__file__), "soak-test.py")
spec = importlib.util.spec_from_file_location("soak_test", SCRIPT)
st = importlib.util.module_from_spec(spec)
spec.loader.exec_module(st)


def sample(cycle, elapsed_s, rss=25.0, fds=18, p50=900.0, zombies=0, alive=True):
    return {
        "cycle": cycle,
        "elapsed_s": float(elapsed_s),
        "alive": alive,
        "rss_mib": float(rss),
        "hwm_mib": float(rss + 2.0),
        "fds": int(fds),
        "zombies": int(zombies),
        "lat_p50_us": float(p50),
        "lat_p95_us": float(p50 * 1.3),
        "lat_max_us": float(p50 * 1.6),
        "reloads": cycle,
    }


class TestSoakTest(unittest.TestCase):
    def test_parse_duration(self):
        self.assertEqual(st.parse_duration("4h"), 14400.0)
        self.assertEqual(st.parse_duration("30m"), 1800.0)
        self.assertEqual(st.parse_duration("180s"), 180.0)
        self.assertEqual(st.parse_duration("120"), 120.0)
        for bad in ("", "0s", "-5m", "10d", "abc"):
            with self.assertRaises(ValueError):
                st.parse_duration(bad)

    def test_healthy_steady_state_passes_with_warmup_ramp(self):
        rows = [
            sample(1, 5, rss=18.0, fds=16),
            sample(2, 10, rss=22.0, fds=17),
            sample(3, 15, rss=25.0, fds=18),
        ] + [sample(i, i * 5, rss=26.0 + (i % 2) * 0.2, fds=18, p50=950.0) for i in range(4, 20)]
        res = st.analyze_samples(rows)
        self.assertTrue(res["ok"], res["failures"])
        self.assertEqual(res["summary"]["fd_delta"], 0.0)

    def test_detects_fd_leak(self):
        rows = [sample(i, i * 5, fds=18 + i) for i in range(1, 16)]
        res = st.analyze_samples(rows)
        self.assertFalse(res["ok"])
        self.assertTrue(any("FD count grew" in f for f in res["failures"]))

    def test_detects_rss_leak(self):
        rows = [sample(i, i * 10, rss=20.0 + i * 2.5) for i in range(1, 20)]
        res = st.analyze_samples(rows)
        self.assertFalse(res["ok"])
        self.assertTrue(any("RSS grew" in f for f in res["failures"]))

    def test_detects_latency_degradation_and_zombies(self):
        rows = [sample(i, i * 5, p50=800.0 if i < 10 else 2500.0, zombies=1 if i == 12 else 0) for i in range(1, 18)]
        res = st.analyze_samples(rows)
        self.assertFalse(res["ok"])
        joined = "\n".join(res["failures"])
        self.assertIn("latency p50 degraded", joined)
        self.assertIn("zombie", joined)

    def test_cli_analyze_exit_codes(self):
        with tempfile.TemporaryDirectory(prefix="zterm-soak-unit-") as d:
            ok_p = os.path.join(d, "ok.jsonl")
            bad_p = os.path.join(d, "bad.jsonl")
            with open(ok_p, "w", encoding="utf-8") as f:
                for i in range(1, 12):
                    f.write(json.dumps(sample(i, i * 5)) + "\n")
            with open(bad_p, "w", encoding="utf-8") as f:
                for i in range(1, 12):
                    f.write(json.dumps(sample(i, i * 5, fds=18 + i)) + "\n")

            r_ok = subprocess.run([sys.executable, SCRIPT, "--analyze", ok_p], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertIn("Verdict: PASS", r_ok.stdout)

            r_bad = subprocess.run([sys.executable, SCRIPT, "--analyze", bad_p], capture_output=True, text=True)
            self.assertEqual(r_bad.returncode, 1, r_bad.stdout + r_bad.stderr)
            self.assertIn("Verdict: FAIL", r_bad.stdout)


if __name__ == "__main__":
    unittest.main()
