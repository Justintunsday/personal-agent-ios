#!/usr/bin/env python3
"""Automated tests for Phase 6 Spec §27.5 privacy auditor and Spec §28 one-shot vPhone evidence collector."""
from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
PRIVACY_SCRIPT = ROOT / "scripts/privacy_and_repo_audit.py"
ONESHOT_SCRIPT = ROOT / "scripts/vphone_one_shot_verify.py"

SPEC_28_REQUIRED_FIELDS = {
    "testDate",
    "deviceModel",
    "deviceKind",
    "iosVersion",
    "iosBuild",
    "jailbreakEnvironment",
    "bootstrapType",
    "packageVersion",
    "sourceCommit",
    "artifactSHA256",
    "executionUID",
    "requiredPermissions",
    "operationTested",
    "expectedResult",
    "actualResult",
    "readbackResult",
    "originalStateRestored",
    "systemCrashOccurred",
    "safeModeTriggered",
    "unverifiedBoundaries",
    "status",
}


class Phase6ToolingTests(unittest.TestCase):
    def test_repo_privacy_audit_passes_cleanly_on_current_repo(self) -> None:
        res = subprocess.run(
            [sys.executable, str(PRIVACY_SCRIPT), "--root", str(ROOT)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, msg=f"Privacy audit failed:\n{res.stdout}\n{res.stderr}")
        report = json.loads(res.stdout)
        self.assertTrue(report["passed"])
        self.assertEqual(report["findings_count"], 0)
        self.assertGreater(report["files_scanned"], 50)

    def test_repo_privacy_audit_catches_secrets_dbs_and_raw_screenshots(self) -> None:
        with tempfile.TemporaryDirectory(prefix="pa-priv-test-") as tmp_str:
            tmp = Path(tmp_str)
            (tmp / "Evidence").mkdir()
            (tmp / "Evidence/leak.png").write_bytes(b"\x89PNG\r\n\x1a\n")
            (tmp / "leak.secret").write_text("top-secret", encoding="utf-8")
            (tmp / "config.txt").write_text("key = sk-live-1234567890abcdefghijklmnop\n", encoding="utf-8")
            (tmp / "priv.txt").write_text("-----BEGIN PRIVATE KEY-----\nMIIE\n-----END PRIVATE KEY-----\n", encoding="utf-8")

            res = subprocess.run(
                [sys.executable, str(PRIVACY_SCRIPT), "--root", str(tmp), "--no-git"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(res.returncode, 0, "Audit MUST fail when secrets/raw screenshots exist")
            report = json.loads(res.stdout)
            self.assertFalse(report["passed"])
            rules = {f["rule"] for f in report["findings"]}
            self.assertIn("raw_screenshot_in_evidence", rules)
            self.assertIn("forbidden_sensitive_file", rules)
            self.assertIn("openai_or_deepseek_key", rules)
            self.assertIn("pem_private_key", rules)

    def test_one_shot_verifier_dry_run_emits_spec28_json_spec32_md_and_never_fakes_device_verified(self) -> None:
        agentd_bin = ROOT / ".build/debug/agentd"
        execd_bin = ROOT / ".build/debug/agent-execd"
        if not (agentd_bin.is_file() and execd_bin.is_file()):
            self.skipTest("Compiled .build/debug/agentd and agent-execd required for one-shot dry-run test")

        with tempfile.TemporaryDirectory(prefix="pa-oneshot-test-") as tmp_str:
            tmp = Path(tmp_str)
            out_json = tmp / "evidence.json"
            out_md = tmp / "report.md"

            # Even if caller passes --device-kind vphone during dry-run-host, status MUST remain HOST_TESTED!
            res = subprocess.run(
                [
                    sys.executable,
                    str(ONESHOT_SCRIPT),
                    "--mode", "dry-run-host",
                    "--device-kind", "vphone",
                    "--agentd", str(agentd_bin),
                    "--execd", str(execd_bin),
                    "--bench-iterations", "3",
                    "--output-json", str(out_json),
                    "--output-md", str(out_md),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, msg=f"One-shot dry-run failed:\n{res.stdout}\n{res.stderr}")
            evidence = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(evidence["schema"], "personal-agent-ios.device-evidence.v1")
            rec = evidence["records"][0]
            self.assertTrue(SPEC_28_REQUIRED_FIELDS.issubset(rec.keys()))
            self.assertEqual(rec["status"], "HOST_TESTED", "Host dry-run MUST NEVER claim VPHONE_VERIFIED or DEVICE_VERIFIED")
            self.assertEqual(evidence["probe_summary"]["openCodeRunningProcesses"], 0)
            self.assertEqual(evidence["probe_summary"]["codexRunningProcesses"], 0)

            md = out_md.read_text(encoding="utf-8")
            for heading in (
                "## 1. 已完成内容",
                "## 2. 真实修改文件",
                "## 3. 构建结果",
                "## 4. 测试结果",
                "## 5. 设备验证证据",
                "## 6. 当前性能数据",
                "## 7. 已发现的问题",
                "## 8. 尚未验证的能力",
                "## 9. 下一阶段建议",
            ):
                self.assertIn(heading, md, f"Missing mandatory Spec §32 heading: {heading}")


if __name__ == "__main__":
    unittest.main()
