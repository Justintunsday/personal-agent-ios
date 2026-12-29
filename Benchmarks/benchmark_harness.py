#!/usr/bin/env python3
"""Reproducible latency benchmark & percentile reporter for Personal Agent (Spec §23.5).

Measures host or device `agentd --smoke` / IPC latency and reports P50, P90, P95, Max,
error rate, and sample count with explicit environment labeling. Never presents small samples
as statistically authoritative device percentiles.
"""
import argparse
import json
import math
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import time


def percentile(sorted_values: list[float], pct: float) -> float:
    if not sorted_values:
        return 0.0
    idx = min(len(sorted_values) - 1, max(0, math.ceil((pct / 100.0) * len(sorted_values)) - 1))
    return sorted_values[idx]


def run_benchmark(agentd_bin: Path, iterations: int) -> dict:
    samples_ms: list[float] = []
    errors = 0
    with tempfile.TemporaryDirectory(prefix="pa-bench-") as tmp:
        for _ in range(iterations):
            t0 = time.monotonic_ns()
            res = subprocess.run(
                [str(agentd_bin), "--state-dir", tmp, "--smoke"],
                capture_output=True,
                text=True,
            )
            elapsed_ms = (time.monotonic_ns() - t0) / 1_000_000.0
            if res.returncode == 0:
                samples_ms.append(elapsed_ms)
            else:
                errors += 1

    samples_ms.sort()
    is_ios = platform.system() == "Darwin" and (
        Path("/var/jb").exists() or shutil.which("jbroot") is not None
    )
    return {
        "benchmark": "agentd_cold_startup_sqlite_wal_ipc_handshake_diagnostics",
        "environment": f"{platform.system()}-{platform.machine()}",
        "is_ios_device": is_ios,
        "sample_count": iterations,
        "success_count": len(samples_ms),
        "error_rate": errors / max(1, iterations),
        "p50_ms": round(percentile(samples_ms, 50), 2),
        "p90_ms": round(percentile(samples_ms, 90), 2),
        "p95_ms": round(percentile(samples_ms, 95), 2),
        "max_ms": round(max(samples_ms) if samples_ms else 0.0, 2),
        "note": (
            "On-device cold-process startup + SQLite WAL + authenticated Unix socket IPC smoke benchmark."
            if is_ios
            else "Host-only cold-process startup + SQLite WAL + authenticated Unix socket IPC smoke benchmark; NOT a vPhone or physical iPhone measurement."
        ),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--agentd", type=Path, default=Path(".build/debug/agentd"))
    parser.add_argument("--iterations", type=int, default=20)
    args = parser.parse_args()
    report = run_benchmark(args.agentd, args.iterations)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
