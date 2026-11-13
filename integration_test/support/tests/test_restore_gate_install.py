"""Run the real entry point with fake executables. No Android connection."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "restore_gate_device.sh"
GATE = "com.fentanest.mysafetyreport.restoregate"
BASE = "com.fentanest.mysafetyreport.restorebase"
PROTECTED = ("com.fentanest.mysafetyreport", "com.fentanest.mysafetyreport.v3stagingprobe")


class InstallSafetyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.calls = self.root / "calls"
        self.apk = self.root / "test.apk"
        self.apk.touch()
        self.adb = self.root / "fake-adb"
        self.adb.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$CALLS"\nprintf "Success\\n"\n')
        self.adb.chmod(0o755)
        self.analyzer = self.root / "fake-apkanalyzer"
        self.analyzer.write_text('#!/bin/sh\n[ "$1 $2" = "manifest application-id" ] || exit 9\n[ "$MANIFEST" != "ERROR" ] || exit 1\nprintf "%s\\n" "$MANIFEST"\n')
        self.analyzer.chmod(0o755)
        self.env = {**os.environ, "ADB": str(self.adb), "SR_GATE_SERIAL": "NO_DEVICE_STUB",
                    "SR_GATE_APKANALYZER": str(self.analyzer), "CALLS": str(self.calls)}

    def invoke(self, manifest, *args):
        return subprocess.run(["bash", str(SCRIPT), *map(str, args)],
                              env={**self.env, "MANIFEST": manifest}, capture_output=True, text=True)

    def test_only_matching_allowed_manifest_is_installed(self):
        for package in (GATE, BASE):
            with self.subTest(package=package):
                result = self.invoke(package, "install", self.apk, package)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"install -r -t {self.apk}", self.calls.read_text())

    def test_unsafe_missing_mismatched_or_unreadable_apk_never_calls_adb(self):
        for manifest in (*PROTECTED, BASE, "other.package", "", "ERROR", GATE + "\n" + BASE):
            with self.subTest(manifest=manifest):
                result = self.invoke(manifest, "install", self.apk, GATE)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.calls.exists())
        self.assertNotEqual(self.invoke(GATE, "install", self.root / "absent.apk", GATE).returncode, 0)
        self.assertFalse(self.calls.exists())

    def test_protected_package_rejected_before_all_operations(self):
        for package in (*PROTECTED, GATE + ";echo injected"):
            for args in (("install", self.apk, package), ("uninstall", package),
                         ("run", package, "suite", self.root, "1", "--clear"),
                         ("collect", package, "a" * 32, "suite", self.root, "--stop")):
                with self.subTest(args=args):
                    self.assertNotEqual(self.invoke(GATE, *args).returncode, 0)
                    self.assertFalse(self.calls.exists())


if __name__ == "__main__":
    unittest.main()
