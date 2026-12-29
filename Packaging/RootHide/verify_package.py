#!/usr/bin/env python3
"""Static CI verifier for personal-agent-ios RootHide & Rootless Debian packages.

Verifies:
  1. Valid Debian ar archive + control.tar.xz + data.tar.xz (no path traversal, no absolute symlinks)
  2. Strict Architecture <-> path-layout pairing:
     - iphoneos-arm64e (RootHide): ZERO var/jb/ paths allowed
     - iphoneos-arm64 (Rootless): ALL paths under var/jb/
  3. Non-root LaunchDaemon enforcement (UserName == mobile, never root)
  4. Zero forbidden heavy runtime dependencies (node26, opencode, codex)
  5. Maintainer script syntax check (sh -n)
  6. Mach-O arm64 / PLATFORM_IOS validation when Mach-O binaries are packaged
  7. Explicit UNVERIFIED ON DEVICE status banner (Spec §0.3 #5, §28)
"""
import argparse
import io
import json
from pathlib import Path, PurePosixPath
import plistlib
import struct
import subprocess
import sys
import tarfile
import tempfile

FORBIDDEN_DEPS = ("node26", "nodejs", "opencode", "codex")


def read_tar_xz(payload: bytes) -> tuple[dict[str, tuple[bytes, int]], dict[str, str]]:
    files: dict[str, tuple[bytes, int]] = {}
    links: dict[str, str] = {}
    with tarfile.open(fileobj=io.BytesIO(payload), mode="r:xz") as tf:
        for item in tf:
            name = item.name.removeprefix("./")
            if not name or name.startswith("/") or ".." in PurePosixPath(name).parts:
                raise AssertionError(f"Unsafe tar member path: {item.name!r}")
            if item.isdir():
                continue
            if item.isfile():
                extracted = tf.extractfile(item)
                assert extracted is not None
                files[name] = (extracted.read(), item.mode)
            elif item.issym():
                if item.linkname.startswith("/"):
                    raise AssertionError(f"Absolute symlink forbidden: {name} -> {item.linkname}")
                links[name] = item.linkname
            else:
                raise AssertionError(f"Unsupported tar entry type: {name}")
    return files, links


def parse_deb(path: Path) -> tuple[dict[str, str], dict[str, tuple[bytes, int]], dict[str, tuple[bytes, int]], dict[str, str]]:
    raw = path.read_bytes()
    if raw[:8] != b"!<arch>\n":
        raise AssertionError("Not a Debian ar archive")
    pos = 8
    members: dict[str, bytes] = {}
    while pos < len(raw):
        hdr = raw[pos : pos + 60]
        if len(hdr) != 60 or hdr[-2:] != b"`\n":
            raise AssertionError("Malformed ar header")
        name = hdr[:16].decode("ascii").strip().removesuffix("/")
        size = int(hdr[48:58])
        members[name] = raw[pos + 60 : pos + 60 + size]
        pos += 60 + size + (size % 2)
    assert set(members) == {"debian-binary", "control.tar.xz", "data.tar.xz"}, f"Unexpected members: {set(members)}"
    assert members["debian-binary"] == b"2.0\n", "Invalid debian-binary"

    ctrl_files, _ = read_tar_xz(members["control.tar.xz"])
    data_files, data_links = read_tar_xz(members["data.tar.xz"])

    fields: dict[str, str] = {}
    for line in ctrl_files["control"][0].decode("utf-8").splitlines():
        if line and not line.startswith((" ", "\t")):
            k, v = line.split(":", 1)
            fields[k.strip()] = v.strip()
    return fields, ctrl_files, data_files, data_links


def verify_macho_arm64_ios(name: str, data: bytes) -> None:
    if len(data) < 32:
        raise AssertionError(f"{name}: too small to be Mach-O")
    magic, cputype, _cpusubtype, filetype, ncmds, sizeofcmds, _flags, _reserved = struct.unpack("<IIIIIIII", data[:32])
    assert magic == 0xFEEDFACF, f"{name}: expected MH_MAGIC_64, got {hex(magic)}"
    assert cputype == 0x0100000C, f"{name}: expected CPU_TYPE_ARM64, got {hex(cputype)}"
    assert filetype in (2, 6), f"{name}: expected MH_EXECUTE or MH_DYLIB, got {filetype}"
    assert ncmds <= 10000 and sizeofcmds <= 16 * 1024 * 1024, f"{name}: abnormal load commands"
    pos = 32
    ios_platform_cmds = 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", data[pos : pos + 8])
        if cmd == 0x32:  # LC_BUILD_VERSION
            platform_id = struct.unpack("<I", data[pos + 8 : pos + 12])[0]
            assert platform_id == 2, f"{name}: expected PLATFORM_IOS (2), got {platform_id}"
            ios_platform_cmds += 1
        elif cmd == 0x25:  # LC_VERSION_MIN_IPHONEOS
            ios_platform_cmds += 1
        pos += cmdsize
    assert ios_platform_cmds == 1, f"{name}: expected exactly 1 iOS platform load command, found {ios_platform_cmds}"


def verify_deb(path: Path) -> dict:
    fields, ctrl_files, data_files, data_links = parse_deb(path)
    arch = fields.get("Architecture")
    assert arch in ("iphoneos-arm64e", "iphoneos-arm64"), f"Unexpected Architecture: {arch}"

    depends = fields.get("Depends", "").lower()
    for forbidden in FORBIDDEN_DEPS:
        assert forbidden not in depends, f"Core package must not depend on {forbidden}: {depends}"

    # Verify strict RootHide vs Rootless layout separation
    all_paths = list(data_files.keys()) + list(data_links.keys())
    assert len(all_paths) > 0, "Empty data.tar.xz"
    if arch == "iphoneos-arm64e":
        for p in all_paths:
            assert not p.startswith("var/jb/"), f"RootHide package must not contain var/jb prefix: {p}"
    else:
        for p in all_paths:
            assert p.startswith("var/jb/"), f"Rootless package must place files under var/jb/: {p}"

    # Verify non-root LaunchDaemons
    plists_checked = 0
    macho_checked = 0
    for p, (content, _mode) in data_files.items():
        if p.endswith(".plist") and "LaunchDaemons/" in p:
            pl = plistlib.loads(content)
            assert pl.get("UserName") == "mobile", f"{p}: LaunchDaemon MUST run as mobile, not root"
            assert pl.get("GroupName") == "mobile", f"{p}: LaunchDaemon GroupName MUST be mobile"
            plists_checked += 1
        elif len(content) >= 4 and content[:4] == b"\xcf\xfa\xed\xfe":
            verify_macho_arm64_ios(p, content)
            macho_checked += 1

    assert plists_checked >= 2, f"Expected >=2 LaunchDaemon plists, found {plists_checked}"

    # Validate maintainer scripts with sh -n
    for script_name in ("postinst", "prerm"):
        assert script_name in ctrl_files, f"Missing maintainer script {script_name}"
        with tempfile.NamedTemporaryFile("wb", suffix=".sh", delete=True) as tf:
            tf.write(ctrl_files[script_name][0])
            tf.flush()
            res = subprocess.run(["sh", "-n", tf.name], capture_output=True, text=True)
            assert res.returncode == 0, f"{script_name} failed sh -n: {res.stderr}"

    return {
        "package": path.name,
        "architecture": arch,
        "version": fields.get("Version"),
        "files_count": len(data_files),
        "launchdaemons_verified_non_root": plists_checked,
        "macho_binaries_verified": macho_checked,
        "static_checks_passed": True,
        "device_verification_status": "UNVERIFIED_ON_DEVICE",
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("debs", nargs="+", type=Path)
    args = parser.parse_args()
    reports = []
    for deb in args.debs:
        reports.append(verify_deb(deb))
    print(json.dumps({"verified_packages": reports, "banner": "STATIC PACKAGE CHECKS PASSED — UNVERIFIED ON DEVICE"}, indent=2))


if __name__ == "__main__":
    main()
