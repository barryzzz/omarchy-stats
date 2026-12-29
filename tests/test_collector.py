#!/usr/bin/env python3
"""Unit and smoke tests for collector.py."""

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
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
        # Use a private 0700 test cache inside ROOT (non-writable ancestors)
        # so the native C build + pinned /proc/self/fd exec path is exercised.
        priv_cache = tempfile.mkdtemp(prefix=".test-cache-", dir=ROOT)
        os.chmod(priv_cache, 0o700)
        try:
            env = dict(os.environ)
            env["XDG_CACHE_HOME"] = priv_cache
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

            # Confirm the native C binary + sha256 stamp were actually created
            cache_dir = os.path.join(priv_cache, "omarchy", "io.github.barryzzz.stats")
            self.assertTrue(os.path.isdir(cache_dir))
            cached_files = os.listdir(cache_dir)
            self.assertTrue(any(f.startswith("stats-collector-") and not f.endswith(".sha256") for f in cached_files))
            self.assertTrue(any(f.endswith(".sha256") for f in cached_files))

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
                proc.stdin.write(json.dumps({"detailTab": "sensors", "refresh": True}) + "\n")
                proc.stdin.flush()
                s1 = json.loads(proc.stdout.readline())
                self.assertGreater(len(s1["sensors"]["temps"]), 0)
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
        finally:
            shutil.rmtree(priv_cache, ignore_errors=True)

    def test_launcher_rejects_tampered_cache_symlinks_and_writable_ancestors(self):
        launcher = os.path.join(ROOT, "run-collector.sh")
        src_path = os.path.join(ROOT, "collector.c")
        with open(src_path, "rb") as sf:
            src_hash = hashlib.sha256(sf.read()).hexdigest()

        # Case 1: World-writable ancestor (/tmp) -> must refuse cache & fall back to collector.py
        shared_tmp = tempfile.mkdtemp(prefix="omarchy-stats-shared-")
        try:
            env = dict(os.environ)
            env["XDG_CACHE_HOME"] = shared_tmp
            out = subprocess.check_output(["bash", launcher, "--once"], text=True, timeout=10, env=env)
            self.assertIn("cpu", json.loads(out))
            self.assertEqual(os.listdir(shared_tmp), [], "must not write cache under writable /tmp ancestor")
        finally:
            shutil.rmtree(shared_tmp, ignore_errors=True)

        # Case 2: Group-writable ancestor (0770) -> must refuse cache & fall back
        grp_dir = tempfile.mkdtemp(prefix=".test-grp-", dir=ROOT)
        os.chmod(grp_dir, 0o770)
        try:
            sub_cache = os.path.join(grp_dir, "cache")
            os.makedirs(sub_cache, mode=0o700)
            env = dict(os.environ)
            env["XDG_CACHE_HOME"] = sub_cache
            out = subprocess.check_output(["bash", launcher, "--once"], text=True, timeout=10, env=env)
            self.assertIn("cpu", json.loads(out))
            self.assertEqual(os.listdir(sub_cache), [], "must not write cache under group-writable ancestor")
        finally:
            shutil.rmtree(grp_dir, ignore_errors=True)

        # Case 3: Inside a trusted private dir, reject symlinked binary, tampered binary, and symlinked subdir
        priv_cache = tempfile.mkdtemp(prefix=".test-sec-", dir=ROOT)
        os.chmod(priv_cache, 0o700)
        try:
            omarchy_dir = os.path.join(priv_cache, "omarchy")
            cache_dir = os.path.join(omarchy_dir, "io.github.barryzzz.stats")
            os.makedirs(cache_dir, mode=0o700)
            os.chmod(omarchy_dir, 0o700)
            os.chmod(cache_dir, 0o700)
            bin_path = os.path.join(cache_dir, f"stats-collector-{src_hash[:12]}")
            poison_target = os.path.join(priv_cache, "poison.sh")
            with open(poison_target, "w", encoding="utf-8") as f:
                f.write("#!/bin/sh\necho POISONED_EXECUTION\n")
            os.chmod(poison_target, 0o700)
            os.symlink(poison_target, bin_path)

            env = dict(os.environ)
            env["XDG_CACHE_HOME"] = priv_cache
            out = subprocess.check_output(["bash", launcher, "--once"], text=True, timeout=10, env=env)
            self.assertNotIn("POISONED_EXECUTION", out)
            self.assertIn("cpu", json.loads(out))
            self.assertFalse(os.path.islink(bin_path))

            # Replace compiled binary with tampered executable -> must reject & rebuild
            with open(bin_path, "w", encoding="utf-8") as f:
                f.write("#!/bin/sh\necho TAMPERED_BINARY\n")
            os.chmod(bin_path, 0o700)
            out2 = subprocess.check_output(["bash", launcher, "--once"], text=True, timeout=10, env=env)
            self.assertNotIn("TAMPERED_BINARY", out2)
            self.assertIn("cpu", json.loads(out2))

            # Symlinked omarchy subdir -> must refuse cache and fall back to collector.py
            shutil.rmtree(os.path.join(priv_cache, "omarchy"))
            real_dir = os.path.join(priv_cache, "real_target")
            os.makedirs(real_dir, mode=0o700)
            os.symlink(real_dir, os.path.join(priv_cache, "omarchy"))
            out3 = subprocess.check_output(["bash", launcher, "--once"], text=True, timeout=10, env=env)
            self.assertIn("cpu", json.loads(out3))
            self.assertEqual(os.listdir(real_dir), [])
        finally:
            shutil.rmtree(priv_cache, ignore_errors=True)

    def test_stalled_mount_probe_does_not_block_telemetry(self):
        orig_read = collector.read_disk_mounts
        try:
            def slow_mounts():
                time.sleep(1.5)
                return []

            collector.read_disk_mounts = slow_mounts
            c = collector.TelemetryCollector()
            try:
                t0 = time.monotonic()
                snap = c.sample(detail_tab="disk")
                elapsed = time.monotonic() - t0
                self.assertLess(elapsed, 0.4, f"sample() blocked for {elapsed:.2f}s on stalled mount")
                self.assertIn("cpu", snap)
                self.assertIn("disk", snap)
            finally:
                c.close()
        finally:
            collector.read_disk_mounts = orig_read


if __name__ == "__main__":
    unittest.main()
