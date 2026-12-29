#!/usr/bin/env python3
"""Spec §27.5 Repository & Artifact Data Privacy Auditor for personal-agent-ios.

Audits tracked files (or a supplied directory) to guarantee that ZERO real credentials,
private keys, raw SQLite databases, `.secret` files, private logs, or raw screenshots
are ever committed to Git or packaged into CI build artifacts.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

FORBIDDEN_EXTENSIONS = {
    ".pem", ".key", ".p12", ".mobileprovision", ".secret",
    ".sqlite", ".sqlite3", ".db", ".db-wal", ".db-shm",
}
FORBIDDEN_PATH_PREFIXES = (
    "Evidence/private/",
    "Evidence/raw-screenshots/",
)
FORBIDDEN_IMAGE_EXTS_IN_EVIDENCE = {".png", ".jpg", ".jpeg", ".heic", ".webp"}

# High-confidence credential patterns (synthetic test tokens in Tests/ are explicitly scoped)
SECRET_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("pem_private_key", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |ENCRYPTED )?PRIVATE KEY-----")),
    ("github_pat", re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}\b")),
    ("openai_or_deepseek_key", re.compile(r"\bsk-(?:proj-|live-|ant-)?[A-Za-z0-9_-]{20,}\b")),
    ("aws_access_key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("google_api_key", re.compile(r"\bAIza[0-9A-Za-z\-_]{35}\b")),
    ("jwt_token", re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b")),
]


def list_target_files(root: Path, use_git: bool) -> list[Path]:
    if use_git and (root / ".git").exists():
        res = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z"],
            capture_output=True,
            check=True,
        )
        rel_paths = [p.decode("utf-8") for p in res.stdout.split(b"\x00") if p]
        return [root / rel for rel in rel_paths if (root / rel).is_file()]
    files: list[Path] = []
    for p in sorted(root.rglob("*")):
        if not p.is_file():
            continue
        parts = set(p.relative_to(root).parts)
        if ".git" in parts or ".build" in parts or "__pycache__" in parts:
            continue
        files.append(p)
    return files


def audit_directory(root: Path, use_git: bool = True) -> dict:
    files = list_target_files(root, use_git=use_git)
    findings: list[dict] = []

    for path in files:
        rel = path.relative_to(root).as_posix()
        suffix = path.suffix.lower()

        # 1. Forbidden file extensions & private evidence paths
        if suffix in FORBIDDEN_EXTENSIONS or path.name == ".env":
            findings.append({"path": rel, "rule": "forbidden_sensitive_file", "detail": f"Sensitive extension/file: {path.name}"})
            continue
        for prefix in FORBIDDEN_PATH_PREFIXES:
            if rel.startswith(prefix):
                findings.append({"path": rel, "rule": "forbidden_private_evidence_path", "detail": f"Must never commit under {prefix}"})
        if rel.startswith("Evidence/") and suffix in FORBIDDEN_IMAGE_EXTS_IN_EVIDENCE:
            findings.append({"path": rel, "rule": "raw_screenshot_in_evidence", "detail": "Raw screenshots must never be committed (Spec §27.5)"})
            continue

        # 2. Content secret scan (skip intentional synthetic redaction fixtures inside Tests/)
        if rel.startswith("Tests/"):
            continue
        try:
            raw = path.read_bytes()
        except OSError:
            continue
        if len(raw) > 2 * 1024 * 1024 or b"\x00" in raw[:4096]:
            continue
        text = raw.decode("utf-8", errors="ignore")
        for rule_name, pattern in SECRET_PATTERNS:
            if pattern.search(text):
                findings.append({
                    "path": rel,
                    "rule": rule_name,
                    "detail": f"Matched secret pattern {rule_name} outside Tests/",
                })

    return {
        "schema": "personal-agent-ios.privacy-audit.v1",
        "root": str(root),
        "files_scanned": len(files),
        "findings_count": len(findings),
        "passed": len(findings) == 0,
        "findings": findings,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--no-git", action="store_true", help="Scan filesystem instead of git ls-files")
    args = parser.parse_args()

    report = audit_directory(args.root.resolve(), use_git=not args.no_git)
    print(json.dumps(report, indent=2, ensure_ascii=False))
    if not report["passed"]:
        sys.exit(1)


if __name__ == "__main__":
    main()
