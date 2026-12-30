#!/usr/bin/env python3
"""Build PersonalAgent.app (iOS 26 Liquid Glass / iOS 16+ fallback), agentd, agent-execd, and launchers on macOS.

Adapted from ios-control-bridge `codex/bridgechat-markdown` apps/bridgechat/build.py:
  - Auto-detects iOS SDK version and enables `-D PERSONAL_AGENT_IOS26` when SDK >= 26
  - Verifies linked `glassEffect`/`GlassEffectContainer` symbols and `vtool -show-build` SDK version
  - Builds non-root Swift binaries (`agentd`, `agent-execd`) + compiled C Mach-O RootHide/Rootless launchers
  - Packages IPA + calls Packaging/RootHide/package_deb.py + verify_package.py
  - Signs executables with `ldid` / `codesign`, and any bundled `.dylib` strictly with Apple `codesign` (never `ldid`)
"""
import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[1]
BUNDLE_ID = "com.personalagent.ios"
VERSION = "0.7.0"
BUILD_NUMBER = "1"
MIN_IOS = "16.1"


def run(cmd: list[str], cwd: Path | None = None, timeout: int = 300) -> str:
    res = subprocess.run([str(c) for c in cmd], cwd=cwd, capture_output=True, text=True, timeout=timeout)
    if res.returncode != 0:
        raise RuntimeError(f"Command failed ({res.returncode}): {' '.join(map(str, cmd))}\n{res.stdout}\n{res.stderr}")
    return res.stdout.strip()


def sdk_version(sdk_path: Path) -> str:
    for fname in ("SDKSettings.json", "SDKSettings.plist"):
        p = sdk_path / fname
        if p.is_file():
            data = json.loads(p.read_text()) if p.suffix == ".json" else plistlib.loads(p.read_bytes())
            ver = str(data.get("Version", ""))
            if re.fullmatch(r"\d+(?:\.\d+){0,2}", ver):
                return ver
    m = re.search(r"iPhone(?:OS|Simulator)(\d+(?:\.\d+){0,2})\.sdk", sdk_path.name)
    if m:
        return m.group(1)
    raise ValueError(f"Cannot determine SDK version from {sdk_path}")


def app_info_plist(simulator: bool, sdk_ver: str) -> dict:
    return {
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleExecutable": "PersonalAgent",
        "CFBundleName": "PersonalAgent",
        "CFBundleDisplayName": "Personal Agent",
        "CFBundlePackageType": "APPL",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleShortVersionString": VERSION,
        "CFBundleVersion": BUILD_NUMBER,
        "CFBundleDevelopmentRegion": "zh_CN",
        "CFBundleSupportedPlatforms": ["iPhoneSimulator" if simulator else "iPhoneOS"],
        "MinimumOSVersion": MIN_IOS,
        "UIDeviceFamily": [1, 2],
        "LSRequiresIPhoneOS": True,
        "UILaunchScreen": {},
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
        "UISupportedInterfaceOrientations": [
            "UIInterfaceOrientationPortrait",
            "UIInterfaceOrientationLandscapeLeft",
            "UIInterfaceOrientationLandscapeRight",
        ],
        "NSSupportsLiveActivities": True,
        "NSSupportsLiveActivitiesFrequentUpdates": False,
        "CFBundleURLTypes": [
            {
                "CFBundleURLName": BUNDLE_ID,
                "CFBundleURLSchemes": ["personalagent"],
            }
        ],
        "NSLocalNetworkUsageDescription": "用于连接本机个人助手后台服务或经用户授权的本地网关。",
        "NSCalendarsUsageDescription": "仅在获得你的明确授权后，用于查询或整理个人日程。",
        "NSRemindersUsageDescription": "仅在获得你的明确授权后，用于查询或整理个人提醒事项。",
        "NSAlarmKitUsageDescription": "仅在获得你的明确授权后，用于创建或管理由个人助手管理的独立闹钟与倒计时提醒。",
        "DTSDKName": ("iphonesimulator" if simulator else "iphoneos") + sdk_ver,
    }


def widget_extension_info_plist(simulator: bool, sdk_ver: str) -> dict:
    return {
        "CFBundleIdentifier": f"{BUNDLE_ID}.widgets",
        "CFBundleExecutable": "PersonalAgentWidgets",
        "CFBundleName": "PersonalAgentWidgets",
        "CFBundleDisplayName": "个人助手小组件",
        "CFBundlePackageType": "XPC!",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleShortVersionString": VERSION,
        "CFBundleVersion": BUILD_NUMBER,
        "CFBundleDevelopmentRegion": "zh_CN",
        "CFBundleSupportedPlatforms": ["iPhoneSimulator" if simulator else "iPhoneOS"],
        "MinimumOSVersion": MIN_IOS,
        "UIDeviceFamily": [1, 2],
        "DTSDKName": ("iphonesimulator" if simulator else "iphoneos") + sdk_ver,
        "NSExtension": {
            "NSExtensionPointIdentifier": "com.apple.widgetkit-extension",
        },
    }


def collect_swift_files(*relative_dirs: str) -> list[Path]:
    files: list[Path] = []
    for rel in relative_dirs:
        base = ROOT / rel
        if base.is_dir():
            files.extend(sorted(base.rglob("*.swift")))
    return files


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", choices=("device", "simulator"), default="device")
    parser.add_argument("--scheme", choices=("roothide", "rootless"), default="roothide")
    parser.add_argument("--sdk", type=Path)
    parser.add_argument("--require-liquid-glass", action="store_true")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "build/ios-out")
    args = parser.parse_args()

    if sys.platform != "darwin":
        raise SystemExit("ERROR: iOS arm64 / Liquid Glass builds require macOS with Xcode iOS SDK (use GitHub Actions macos-26 workflow).")

    simulator = args.platform == "simulator"
    sdk_name = "iphonesimulator" if simulator else "iphoneos"
    sdk = args.sdk or Path(run(["xcrun", "--sdk", sdk_name, "--show-sdk-path"]))
    ver = sdk_version(sdk)
    major = int(ver.split(".")[0])
    modern = major >= 26
    if args.require_liquid_glass and not modern:
        raise RuntimeError(f"iOS 26+ SDK required for Liquid Glass verification; found {ver}")

    arch = "arm64"
    target = f"{arch}-apple-ios{MIN_IOS}{'-simulator' if simulator else ''}"
    work = args.output_dir / f"{args.platform}-{args.scheme}"
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)

    common_flags = [
        "xcrun", "--sdk", sdk_name, "swiftc",
        "-sdk", str(sdk),
        "-target", target,
        "-swift-version", "6",
        "-parse-as-library",
        "-O",
    ]
    if modern:
        common_flags += ["-D", "PERSONAL_AGENT_IOS26"]

    weak_ios26_flags = ["-Xlinker", "-weak_framework", "-Xlinker", "AlarmKit"] if modern else []
    weak_ext_flags = [
        "-Xlinker", "-weak_framework", "-Xlinker", "ActivityKit",
        "-Xlinker", "-weak_framework", "-Xlinker", "WidgetKit",
        "-Xlinker", "-weak_framework", "-Xlinker", "AppIntents",
        *weak_ios26_flags,
    ]

    mod_dir = work / "modules"
    mod_dir.mkdir(parents=True)

    def compile_static_module(name: str, sources: list[Path], extra_flags: list[str] | None = None) -> None:
        lib_path = mod_dir / f"lib{name}.a"
        mod_path = mod_dir / f"{name}.swiftmodule"
        cmd = [
            *common_flags,
            "-module-name", name,
            "-emit-library", "-static",
            "-emit-module",
            "-emit-module-path", str(mod_path),
            "-I", str(mod_dir),
            *(extra_flags or []),
            *[str(p) for p in sources],
            "-o", str(lib_path),
        ]
        run(cmd)

    # 0. Compile shared Swift modules in exact Package.swift dependency order
    compile_static_module("PersonalAgentContracts", collect_swift_files("Contracts"))
    compile_static_module("PersonalAgentPlatform", collect_swift_files("Platform"))
    compile_static_module("PersonalAgentAdapters", collect_swift_files("Adapters"))
    compile_static_module("PersonalAgentCore", collect_swift_files("AgentCore"))
    compile_static_module("PersonalAgentIPC", collect_swift_files("Services/IPC"))
    compile_static_module("PersonalAgentNotifications", collect_swift_files("Services/NotificationService"))
    compile_static_module("PersonalAgentMarkdown", collect_swift_files("App/MarkdownCore"))
    compile_static_module("PersonalAgentWidgetShared", collect_swift_files("App/WidgetShared"), extra_flags=["-application-extension"])

    # 1. Compile PersonalAgent.app (App views + AppIntents + LiveActivityController; exclude standalone modules & WidgetExtension)
    app_bundle = work / "PersonalAgent.app"
    app_bundle.mkdir(parents=True)
    (app_bundle / "Info.plist").write_bytes(plistlib.dumps(app_info_plist(simulator, ver), sort_keys=False))
    excluded_app_dirs = {
        (ROOT / "App/MarkdownCore").resolve(),
        (ROOT / "App/WidgetShared").resolve(),
        (ROOT / "App/WidgetExtension").resolve(),
    }
    app_sources = [
        p for p in collect_swift_files("App")
        if not any(ex in p.resolve().parents for ex in excluded_app_dirs)
    ]
    app_exe = app_bundle / "PersonalAgent"
    run([
        *common_flags,
        "-module-name", "PersonalAgent",
        "-I", str(mod_dir),
        "-L", str(mod_dir),
        *[str(p) for p in app_sources],
        "-lPersonalAgentWidgetShared",
        "-lPersonalAgentIPC",
        "-lPersonalAgentCore",
        "-lPersonalAgentAdapters",
        "-lPersonalAgentPlatform",
        "-lPersonalAgentContracts",
        "-lPersonalAgentMarkdown",
        "-lsqlite3",
        *weak_ext_flags,
        "-o", str(app_exe),
    ])
    app_exe.chmod(0o755)

    # 1b. Compile & embed PersonalAgentWidgets.appex (WidgetKit + ActivityKit + iOS 26 AlarmKit Live Activity)
    widget_bundle = app_bundle / "PlugIns/PersonalAgentWidgets.appex"
    widget_bundle.mkdir(parents=True)
    (widget_bundle / "Info.plist").write_bytes(plistlib.dumps(widget_extension_info_plist(simulator, ver), sort_keys=False))
    widget_exe = widget_bundle / "PersonalAgentWidgets"
    run([
        *common_flags,
        "-application-extension",
        "-module-name", "PersonalAgentWidgets",
        "-I", str(mod_dir),
        "-L", str(mod_dir),
        *[str(p) for p in collect_swift_files("App/WidgetExtension")],
        "-lPersonalAgentWidgetShared",
        "-lPersonalAgentAdapters",
        "-lPersonalAgentPlatform",
        "-lPersonalAgentContracts",
        "-Xlinker", "-weak_framework", "-Xlinker", "ActivityKit",
        *weak_ios26_flags,
        "-o", str(widget_exe),
    ])
    widget_exe.chmod(0o755)

    # 2. Compile non-root Swift daemons (agentd, agent-execd) for device
    if not simulator:
        daemon_weak_flags = [
            "-Xlinker", "-weak_framework", "-Xlinker", "ActivityKit",
            "-Xlinker", "-weak_framework", "-Xlinker", "AppIntents",
            *weak_ios26_flags,
        ]
        agentd_exe = work / "agentd"
        run([
            *common_flags,
            "-module-name", "agentd",
            "-I", str(mod_dir),
            "-L", str(mod_dir),
            str(ROOT / "Services/AgentDaemon/main.swift"),
            "-lPersonalAgentNotifications",
            "-lPersonalAgentIPC",
            "-lPersonalAgentCore",
            "-lPersonalAgentAdapters",
            "-lPersonalAgentPlatform",
            "-lPersonalAgentContracts",
            "-lsqlite3",
            *daemon_weak_flags,
            "-o", str(agentd_exe),
        ])
        execd_exe = work / "agent-execd"
        run([
            *common_flags,
            "-module-name", "agent_execd",
            "-I", str(mod_dir),
            "-L", str(mod_dir),
            str(ROOT / "Services/ExecutionBroker/main.swift"),
            "-lPersonalAgentIPC",
            "-lPersonalAgentCore",
            "-lPersonalAgentAdapters",
            "-lPersonalAgentPlatform",
            "-lPersonalAgentContracts",
            "-lsqlite3",
            *daemon_weak_flags,
            "-o", str(execd_exe),
        ])

        # 3. Compile C Mach-O launchers (RootHide dynamic libroot vs Rootless /var/jb)
        static_prefix = "/var/jb" if args.scheme == "rootless" else ""
        for prog, out_name in (("agentd", "agentd-launcher"), ("agent-execd", "agent-execd-launcher")):
            run([
                "xcrun", "--sdk", "iphoneos", "clang",
                "-target", f"arm64-apple-ios{MIN_IOS}",
                "-isysroot", str(sdk),
                "-O2", "-Wall", "-Wextra", "-Werror",
                f'-DPA_PROGRAM="{prog}"',
                f'-DPA_STATIC_PREFIX="{static_prefix}"',
                str(ROOT / "Packaging/TheosLauncher/agentd-launcher.c"),
                "-o", str(work / out_name),
            ])

        # Verify Liquid Glass, AlarmKit (strictly weak-linked for iOS 16.1 Rootless compat), AppIntents, WidgetKit & SDK 26
        if modern:
            symbols = run(["nm", "-u", str(app_exe)])
            if "glassEffect" not in symbols and "GlassEffectContainer" not in symbols:
                raise RuntimeError("Expected Liquid Glass symbols not linked into PersonalAgent binary")
            for target_bin in (app_exe, widget_exe, agentd_exe, execd_exe):
                vtool_out = run(["xcrun", "vtool", "-show-build", str(target_bin)])
                if not re.search(r"sdk\s+26\.", vtool_out):
                    raise RuntimeError(f"Expected SDK 26 in vtool output for {target_bin.name}:\n{vtool_out}")
                if not re.search(r"minos\s+16\.1", vtool_out):
                    raise RuntimeError(f"Expected minos 16.1 for Rootless compatibility in {target_bin.name}:\n{vtool_out}")
            app_otool = run(["otool", "-L", str(app_exe)])
            widget_otool = run(["otool", "-L", str(widget_exe)])
            if "AppIntents" not in app_otool:
                raise RuntimeError(f"Expected AppIntents framework linked into PersonalAgent:\n{app_otool}")
            if "WidgetKit" not in widget_otool or "ActivityKit" not in widget_otool:
                raise RuntimeError(f"Expected WidgetKit & ActivityKit linked into PersonalAgentWidgets:\n{widget_otool}")
            if "AlarmKit" not in app_otool and "AlarmKit" not in widget_otool:
                raise RuntimeError(f"Expected AlarmKit weak-linked into PersonalAgent or PersonalAgentWidgets:\n{app_otool}\n{widget_otool}")
            for target_bin in (app_exe, widget_exe, agentd_exe, execd_exe):
                otool_out = run(["otool", "-L", str(target_bin)])
                for line in otool_out.splitlines():
                    if "AlarmKit.framework" in line and "weak" not in line:
                        raise RuntimeError(f"AlarmKit MUST be weak-linked for iOS 16.1 Rootless compatibility in {target_bin.name}: {line}")

        # Ad-hoc sign inside-out (embedded .appex MUST be signed before host .app!)
        ent_dir = ROOT / "Packaging/Entitlements"
        run(["codesign", "--force", "--sign", "-", "--entitlements", str(ent_dir / "PersonalAgentWidgets.entitlements"), str(widget_bundle)])
        run(["codesign", "--force", "--sign", "-", "--entitlements", str(ent_dir / "PersonalAgent.entitlements"), str(app_bundle)])
        run(["codesign", "--force", "--sign", "-", "--entitlements", str(ent_dir / "agentd.entitlements"), str(agentd_exe)])
        run(["codesign", "--force", "--sign", "-", "--entitlements", str(ent_dir / "agentd.entitlements"), str(work / "agentd-launcher")])
        run(["codesign", "--force", "--sign", "-", "--entitlements", str(ent_dir / "agent-execd.entitlements"), str(execd_exe)])
        run(["codesign", "--force", "--sign", "-", "--entitlements", str(ent_dir / "agent-execd.entitlements"), str(work / "agent-execd-launcher")])

        # Package IPA
        ipa_path = work / f"PersonalAgent-{VERSION}-{args.scheme}.ipa"
        payload_app = work / "Payload/PersonalAgent.app"
        shutil.copytree(app_bundle, payload_app)
        with zipfile.ZipFile(ipa_path, "w", zipfile.ZIP_DEFLATED) as zf:
            for item in sorted(payload_app.rglob("*")):
                if item.is_file():
                    zf.write(item, item.relative_to(work).as_posix())

        # Package & statically verify Debian .deb
        deb_out = work / "deb"
        run([
            sys.executable, str(ROOT / "Packaging/RootHide/package_deb.py"),
            "--scheme", args.scheme,
            "--version", f"{VERSION}-ios26-native",
            "--binaries-dir", str(work),
            "--output-dir", str(deb_out),
        ])
        debs = sorted(deb_out.glob("*.deb"))
        run([sys.executable, str(ROOT / "Packaging/RootHide/verify_package.py"), *[str(d) for d in debs]])

    manifest = {
        "bundle_id": BUNDLE_ID,
        "widget_extension_bundle_id": f"{BUNDLE_ID}.widgets",
        "version": VERSION,
        "platform": args.platform,
        "scheme": args.scheme,
        "sdk_version": ver,
        "liquid_glass_compiled": modern,
        "alarmkit_compiled": modern,
        "app_intents_compiled": True,
        "widget_extension_embedded": True,
        "built_at": dt.datetime.now(dt.timezone.utc).isoformat(),
        "verification_status": "BUILD_PASSED_UNVERIFIED_ON_DEVICE",
        "app_executable_sha256": hashlib.sha256(app_exe.read_bytes()).hexdigest(),
        "widget_executable_sha256": hashlib.sha256(widget_exe.read_bytes()).hexdigest(),
    }
    (work / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main()
