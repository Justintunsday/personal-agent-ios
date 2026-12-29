#!/usr/bin/env python3
"""Automated unit tests for RootHide/Rootless deterministic .deb packaging & verification."""
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "Packaging/RootHide"))

import package_deb  # noqa: E402
import verify_package  # noqa: E402


class PackagingVerificationTests(unittest.TestCase):
    def test_roothide_and_rootless_roundtrip_and_determinism(self):
        with tempfile.TemporaryDirectory(prefix="pa-pkg-test-") as tmp:
            out1 = Path(tmp) / "run1"
            out2 = Path(tmp) / "run2"
            rh1 = package_deb.stage_payload(REPO_ROOT, "roothide", None, "0.1.0-test", 1798500000, out1)
            rh2 = package_deb.stage_payload(REPO_ROOT, "roothide", None, "0.1.0-test", 1798500000, out2)
            # Byte-for-byte reproducible .deb output
            self.assertEqual(rh1.read_bytes(), rh2.read_bytes())

            rl1 = package_deb.stage_payload(REPO_ROOT, "rootless", None, "0.1.0-test", 1798500000, out1)
            rh_report = verify_package.verify_deb(rh1)
            rl_report = verify_package.verify_deb(rl1)

            self.assertEqual(rh_report["architecture"], "iphoneos-arm64e")
            self.assertEqual(rl_report["architecture"], "iphoneos-arm64")
            self.assertEqual(rh_report["device_verification_status"], "UNVERIFIED_ON_DEVICE")
            self.assertEqual(rl_report["device_verification_status"], "UNVERIFIED_ON_DEVICE")
            self.assertGreaterEqual(rh_report["launchdaemons_verified_non_root"], 2)

    def test_root_launchdaemon_is_rejected(self):
        bad_plist = plistlib.dumps({"Label": "com.bad", "UserName": "root", "ProgramArguments": ["/usr/bin/id"]})
        with self.assertRaises(ValueError):
            package_deb.rewrite_plist_for_scheme(bad_plist, "roothide")

    def test_path_traversal_and_absolute_symlink_rejected(self):
        with self.assertRaises(ValueError):
            package_deb.safe_name("../etc/passwd")
        with self.assertRaises(ValueError):
            package_deb.tar_xz({}, {"usr/bin/link": "/etc/passwd"}, 1798500000)


if __name__ == "__main__":
    unittest.main()
