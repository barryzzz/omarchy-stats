#!/usr/bin/env python3
"""Unit and smoke tests for collector.py."""

import json
import os
import subprocess
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)

import collector  # noqa: E402


class CollectorTests(unittest.TestCase):
    def test_cpu_delta_breakdown(self):
        # First sample returns 0% usage
        zero = collector.cpu_delta_breakdown(None, (100, 0, 50, 850, 0, 0, 0, 0))
        self.assertEqual(zero["usagePct"], 0.0)
        self.assertEqual(zero["idlePct"], 100.0)

        # 25 user + 5 nice + 10 sys + 55 idle + 5 iowait = 100 total => 40% busy
        prev = (100, 10, 50, 500, 20, 0, 0, 0)
        curr = (125, 15, 60, 555, 25, 0, 0, 0)
        b = collector.cpu_delta_breakdown(prev, curr)
        self.assertEqual(b["userPct"], 30.0)
        self.assertEqual(b["systemPct"], 10.0)
        self.assertEqual(b["iowaitPct"], 5.0)
        self.assertEqual(b["usagePct"], 40.0)
        self.assertEqual(b["idlePct"], 60.0)

    def test_physical_disk_regex(self):
        for good in ("nvme0n1", "nvme1n2", "sda", "sdb", "vda", "mmcblk0"):
            self.assertRegex(good, collector.PHYSICAL_DISK_RE)
        for bad in ("nvme0n1p1", "sda1", "zram0", "loop0", "dm-0", "sr0"):
            self.assertNotRegex(bad, collector.PHYSICAL_DISK_RE)

    def test_pick_cpu_temp_priority(self):
        temps = [
            {"chip": "acpitz", "label": "acpitz #1", "value": 28.0},
            {"chip": "coretemp", "label": "Core 0", "value": 41.0},
            {"chip": "coretemp", "label": "Package id 0", "value": 45.0},
        ]
        self.assertEqual(collector.pick_cpu_temp(temps), 45.0)

        amd_temps = [
            {"chip": "acpitz", "label": "acpitz #1", "value": 30.0},
            {"chip": "k10temp", "label": "Tctl", "value": 52.5},
        ]
        self.assertEqual(collector.pick_cpu_temp(amd_temps), 52.5)

    def test_sanitize_str_strips_newlines_and_bounds_length(self):
        s = collector.sanitize_str("hello\nworld\r\x00" + "x" * 100, 20)
        self.assertNotIn("\n", s)
        self.assertNotIn("\r", s)
        self.assertNotIn("\x00", s)
        self.assertEqual(len(s), 20)
        self.assertTrue(s.endswith("…"))

    def test_once_cli_outputs_complete_schema(self):
        script = os.path.join(ROOT, "collector.py")
        out = subprocess.check_output(
            [sys.executable, script, "--once"],
            text=True,
            timeout=5,
        )
        data = json.loads(out)
        for key in ("ts", "cpu", "gpu", "ram", "disk", "net", "sensors"):
            self.assertIn(key, data)
        self.assertGreater(data["cpu"]["cores"], 0)
        self.assertGreater(data["ram"]["totalBytes"], 0)
        self.assertIsInstance(data["disk"]["volumes"], list)
        self.assertIsInstance(data["net"]["interfaces"], list)
        self.assertIsInstance(data["sensors"]["temps"], list)

    def test_streaming_control_and_eof_exit(self):
        script = os.path.join(ROOT, "collector.py")
        proc = subprocess.Popen(
            [sys.executable, script, "--interval-ms", "5000"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            first_line = proc.stdout.readline()
            first = json.loads(first_line)
            self.assertIn("cpu", first)
            # Trigger immediate detail refresh via stdin control protocol
            proc.stdin.write(json.dumps({"detailTab": "cpu", "refresh": True}) + "\n")
            proc.stdin.flush()
            second_line = proc.stdout.readline()
            second = json.loads(second_line)
            self.assertGreater(len(second["cpu"]["perCore"]), 0)
            # Closing stdin must terminate the collector cleanly
            proc.stdin.close()
            rc = proc.wait(timeout=3)
            self.assertEqual(rc, 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
            if proc.stdout and not proc.stdout.closed:
                proc.stdout.close()
            if proc.stderr and not proc.stderr.closed:
                proc.stderr.close()

    def test_native_c_collector_launcher_and_protocol(self):
        launcher = os.path.join(ROOT, "run-collector.sh")
        env = dict(os.environ)
        env["XDG_CACHE_HOME"] = "/tmp/omarchy-stats-test-cache"
        out = subprocess.check_output(
            ["bash", launcher, "--once"],
            text=True,
            timeout=10,
            env=env,
        )
        data = json.loads(out)
        for key in ("ts", "cpu", "gpu", "ram", "disk", "net", "sensors"):
            self.assertIn(key, data)
        self.assertGreater(data["cpu"]["cores"], 0)
        self.assertGreater(data["ram"]["totalBytes"], 0)

        # Streaming test: active-tab detail routing, pause/resume, and EOF exit
        proc = subprocess.Popen(
            ["bash", launcher, "--interval-ms", "5000", "--modules", "cpu,ram,net"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            s0 = json.loads(proc.stdout.readline())
            self.assertEqual(s0["sensors"]["temps"], [])
            # Switch detailTab to sensors -> populates full hwmon sensors
            proc.stdin.write(json.dumps({"detailTab": "sensors", "refresh": True}) + "\n")
            proc.stdin.flush()
            s1 = json.loads(proc.stdout.readline())
            self.assertGreater(len(s1["sensors"]["temps"]), 0)
            # Pause then resume -> must resume cleanly and exit on EOF
            proc.stdin.write(json.dumps({"paused": True}) + "\n")
            proc.stdin.write(json.dumps({"paused": False, "detailTab": "cpu"}) + "\n")
            proc.stdin.flush()
            s2 = json.loads(proc.stdout.readline())
            self.assertGreater(len(s2["cpu"]["perCore"]), 0)
            proc.stdin.close()
            rc = proc.wait(timeout=3)
            self.assertEqual(rc, 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
            if proc.stdout and not proc.stdout.closed:
                proc.stdout.close()
            if proc.stderr and not proc.stderr.closed:
                proc.stderr.close()


if __name__ == "__main__":
    unittest.main()
