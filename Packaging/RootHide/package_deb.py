#!/usr/bin/env python3
"""Deterministic pure-Python Debian .deb packager for personal-agent-ios.

Supports:
  - RootHide (primary): Architecture=iphoneos-arm64e, unprefixed layout (usr/..., Library/..., Applications/...)
  - Rootless (compat):  Architecture=iphoneos-arm64, prefixed layout (var/jb/usr/..., var/jb/Library/...)

Adapted from opencode-ios deterministic ar/tar.xz packaging conventions.
Never depends on node26, opencode, or codex (Spec §6.2).
"""
import argparse
import hashlib
import io
import json
import lzma
from pathlib import Path, PurePosixPath
import plistlib
import tarfile

PACKAGE_ID = "com.personalagent.ios"
DEFAULT_VERSION = "0.1.0-phase1"
SOURCE_DATE_EPOCH = 1798500000

POSTINST_TEMPLATE = """#!/bin/sh
set -e
if command -v jbroot >/dev/null 2>&1; then
    PA_ROOT=$(jbroot / 2>/dev/null || jbroot 2>/dev/null || true)
fi
case "${PA_ROOT:-}" in
    /*) ;;
    *) PA_ROOT="__FALLBACK_ROOT__" ;;
esac
PA_ROOT=${PA_ROOT%/}

STATE_DIR="/var/mobile/Library/Application Support/PersonalAgent"
LOG_DIR="/var/mobile/Library/Logs/PersonalAgent"
mkdir -p "$STATE_DIR/run" "$LOG_DIR"
chown -R mobile:mobile "$STATE_DIR" "$LOG_DIR" 2>/dev/null || true
chmod 0700 "$STATE_DIR" "$STATE_DIR/run" 2>/dev/null || true

PLIST="$PA_ROOT/Library/LaunchDaemons/com.personalagent.agentd.plist"
if [ -f "$PLIST" ] && command -v launchctl >/dev/null 2>&1; then
    launchctl unload -w "$PLIST" >/dev/null 2>&1 || true
    launchctl load -w "$PLIST" >/dev/null 2>&1 || true
fi

APP_BUNDLE="$PA_ROOT/Applications/PersonalAgent.app"
if [ -d "$APP_BUNDLE" ] && command -v uicache >/dev/null 2>&1; then
    uicache -p "$APP_BUNDLE" >/dev/null 2>&1 || true
fi
exit 0
"""

PRERM_TEMPLATE = """#!/bin/sh
set -e
if command -v jbroot >/dev/null 2>&1; then
    PA_ROOT=$(jbroot / 2>/dev/null || jbroot 2>/dev/null || true)
fi
case "${PA_ROOT:-}" in
    /*) ;;
    *) PA_ROOT="__FALLBACK_ROOT__" ;;
esac
PA_ROOT=${PA_ROOT%/}

PLIST="$PA_ROOT/Library/LaunchDaemons/com.personalagent.agentd.plist"
if [ -f "$PLIST" ] && command -v launchctl >/dev/null 2>&1; then
    launchctl unload -w "$PLIST" >/dev/null 2>&1 || true
fi
# Preserve user SQLite WAL database, personal memory, and Keychain credentials across upgrades/removals.
exit 0
"""


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def safe_name(name: str) -> str:
    name = name.removeprefix("./")
    if not name or name.startswith("/") or ".." in PurePosixPath(name).parts or "\\" in name:
        raise ValueError(f"Unsafe archive member name: {name!r}")
    return name


def tar_xz(files: dict[str, tuple[bytes, int]], links: dict[str, str], epoch: int) -> bytes:
    directories: set[str] = set()
    for name in (*files, *links):
        parent = PurePosixPath(safe_name(name)).parent
        while str(parent) != ".":
            directories.add(str(parent))
            parent = parent.parent
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for d in sorted(directories):
            info = tarfile.TarInfo(d + "/")
            info.type = tarfile.DIRTYPE
            info.mode = 0o755
            info.mtime = epoch
            info.uname = "root"
            info.gname = "wheel"
            archive.addfile(info)
        for name, (data, mode) in sorted(files.items()):
            info = tarfile.TarInfo(safe_name(name))
            info.size = len(data)
            info.mode = mode
            info.mtime = epoch
            info.uname = "root"
            info.gname = "wheel"
            archive.addfile(info, io.BytesIO(data))
        for name, target in sorted(links.items()):
            if target.startswith("/"):
                raise ValueError(f"Absolute symlink forbidden: {name} -> {target}")
            info = tarfile.TarInfo(safe_name(name))
            info.type = tarfile.SYMTYPE
            info.linkname = target
            info.mode = 0o777
            info.mtime = epoch
            info.uname = "root"
            info.gname = "wheel"
            archive.addfile(info)
    return lzma.compress(buf.getvalue(), preset=6)


def build_deb(control_files: dict[str, tuple[bytes, int]], data_files: dict[str, tuple[bytes, int]], links: dict[str, str], epoch: int) -> bytes:
    md5sums = "".join(
        f"{hashlib.md5(data, usedforsecurity=False).hexdigest()}  {name}\n"
        for name, (data, _) in sorted(data_files.items())
    ).encode("utf-8")
    all_control = dict(control_files)
    all_control["md5sums"] = (md5sums, 0o644)

    members = [
        ("debian-binary", b"2.0\n"),
        ("control.tar.xz", tar_xz(all_control, {}, epoch)),
        ("data.tar.xz", tar_xz(data_files, links, epoch)),
    ]
    out = b"!<arch>\n"
    for name, payload in members:
        header = f'{name + "/":<16}{epoch:<12}{0:<6}{0:<6}{"100644":<8}{len(payload):<10}`\n'.encode("ascii")
        if len(header) != 60:
            raise ValueError("Invalid ar header width")
        out += header + payload + (b"\n" if len(payload) % 2 else b"")
    return out


def rewrite_plist_for_scheme(raw_plist: bytes, scheme: str) -> bytes:
    obj = plistlib.loads(raw_plist)
    if obj.get("UserName") != "mobile":
        raise ValueError("LaunchDaemon plist MUST enforce UserName=mobile (Spec §6.2)")
    if scheme == "rootless":
        args = obj.get("ProgramArguments", [])
        obj["ProgramArguments"] = [
            ("/var/jb" + a if isinstance(a, str) and a.startswith("/usr/") else a)
            for a in args
        ]
    return plistlib.dumps(obj, sort_keys=True)


def stage_payload(repo_root: Path, scheme: str, binaries_dir: Path | None, version: str, epoch: int, output_dir: Path) -> Path:
    if scheme not in ("roothide", "rootless"):
        raise ValueError(f"Unsupported scheme: {scheme}")

    arch = "iphoneos-arm64e" if scheme == "roothide" else "iphoneos-arm64"
    prefix = "" if scheme == "roothide" else "var/jb/"
    fallback_root = "" if scheme == "roothide" else "/var/jb"

    data_files: dict[str, tuple[bytes, int]] = {}
    links: dict[str, str] = {}

    # LaunchDaemon plists (non-root mobile)
    for plist_name in ("com.personalagent.agentd.plist", "com.personalagent.agent-execd.plist"):
        src = repo_root / "Packaging/LaunchDaemons" / plist_name
        rewritten = rewrite_plist_for_scheme(src.read_bytes(), scheme)
        data_files[f"{prefix}Library/LaunchDaemons/{plist_name}"] = (rewritten, 0o644)

    # Package metadata & entitlements reference copy
    meta = {
        "package": PACKAGE_ID,
        "version": version,
        "scheme": scheme,
        "architecture": arch,
        "verification_status": "UNVERIFIED_ON_DEVICE",
        "requires_ios_target_build": binaries_dir is None,
    }
    data_files[f"{prefix}usr/share/personal-agent/package-manifest.json"] = (
        (json.dumps(meta, indent=2, sort_keys=True) + "\n").encode("utf-8"),
        0o644,
    )

    # Real compiled binaries when provided (e.g. from macOS iOS SDK build or Theos)
    if binaries_dir is not None:
        for name in ("agentd", "agent-execd", "agentd-launcher", "agent-execd-launcher"):
            candidate = binaries_dir / name
            if candidate.is_file():
                data_files[f"{prefix}usr/libexec/personal-agent/{name}"] = (candidate.read_bytes(), 0o755)
        app_dir = binaries_dir / "PersonalAgent.app"
        if app_dir.is_dir():
            for item in sorted(app_dir.rglob("*")):
                if item.is_file():
                    rel = item.relative_to(binaries_dir).as_posix()
                    mode = 0o755 if (item.stat().st_mode & 0o111) else 0o644
                    data_files[f"{prefix}Applications/{rel}"] = (item.read_bytes(), mode)

    installed_kb = max(1, sum(len(d) for d, _ in data_files.values()) // 1024)
    control_text = (
        f"Package: {PACKAGE_ID}\n"
        f"Name: Personal Agent for iOS\n"
        f"Version: {version}\n"
        f"Architecture: {arch}\n"
        f"Maintainer: Personal Agent Project\n"
        f"Depends: firmware (>= 16.0)\n"
        f"Section: System\n"
        f"Priority: optional\n"
        f"Installed-Size: {installed_kb}\n"
        f"Description: Unified non-root Swift personal AI agent daemon and SwiftUI client ({scheme})\n"
    ).encode("utf-8")

    control_files = {
        "control": (control_text, 0o644),
        "postinst": (POSTINST_TEMPLATE.replace("__FALLBACK_ROOT__", fallback_root).encode("utf-8"), 0o755),
        "prerm": (PRERM_TEMPLATE.replace("__FALLBACK_ROOT__", fallback_root).encode("utf-8"), 0o755),
    }

    output_dir.mkdir(parents=True, exist_ok=True)
    deb_path = output_dir / f"{PACKAGE_ID}_{version}_{arch}.deb"
    deb_bytes = build_deb(control_files, data_files, links, epoch)
    deb_path.write_bytes(deb_bytes)
    return deb_path


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scheme", choices=("roothide", "rootless", "both"), default="both")
    parser.add_argument("--version", default=DEFAULT_VERSION)
    parser.add_argument("--binaries-dir", type=Path, default=None)
    parser.add_argument("--output-dir", type=Path, default=Path("build/packages"))
    parser.add_argument("--epoch", type=int, default=SOURCE_DATE_EPOCH)
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[2]
    schemes = ("roothide", "rootless") if args.scheme == "both" else (args.scheme,)
    checksums = []
    for scheme in schemes:
        deb = stage_payload(repo_root, scheme, args.binaries_dir, args.version, args.epoch, args.output_dir)
        digest = sha256_bytes(deb.read_bytes())
        checksums.append(f"{digest}  {deb.name}\n")
        print(f"BUILT {scheme}: {deb} sha256={digest} [UNVERIFIED ON DEVICE]")

    (args.output_dir / "SHA256SUMS").write_text("".join(checksums), encoding="utf-8")


if __name__ == "__main__":
    main()
