# Phase 0 & Phase 1 Verification Status & Device Acceptance Gap Matrix

> **Honesty Rule (Spec §0.3 #5, #6, #17 & §28)**:
> Host compilation (`BUILD_PASSED`), host Swift tests (`HOST_TESTED`), and isolated fixture tests (`FIXTURE_TESTED`) are **NEVER** equivalent to `VPHONE_VERIFIED` or `DEVICE_VERIFIED`.
> Because this build environment is Ubuntu 24.04 Linux x86_64 without a connected RootHide iOS 26.6.2 vPhone or macOS Xcode 26 runner, all iOS-target and device-runtime items are explicitly marked with their true status and concrete acceptance gaps below.

## 1. Phase 0: RootHide Platform & Capability Baseline

| Phase 0 Item | Engineering Status | Verified In This Environment | Device Acceptance Gap (Requires vPhone iOS 26.6.2 RootHide) |
|---|---|---|---|
| RootHide Bootstrap Resolver (`libroot`, `.jbroot`, `.jbroot-<hex>`, traversal/symlink guard) | `HOST_TESTED` | Ancestor `.jbroot-<hex>`, sibling `.jbroot` symlink, Rootless fallback, path-escape rejection | Verify live `dlopen("@executable_path/../lib/libroot.dylib")` + `libroot_get_jbroot_prefix()` on vPhone 23G90 |
| System Version / Build / Identity Probe (`agentd --probe`) | `HOST_TESTED` | Real JSON schema `personal-agent-ios.phase0-probe.v1`, non-root UID check, physical RSS memory readout | Run `agentd --probe` on vPhone to record actual `ProductVersion`, `ProductBuildVersion` (confirm `23G90`), `hw.machine`, `dpkg --print-architecture` |
| Compiled Non-Root C Mach-O Launchers (`agentd-launcher`, `agent-execd-launcher`) | `BUILD_PASSED` (host `clang -Werror`) | Zero warnings for RootHide & Rootless variants; enforces `geteuid() != 0` | Cross-compile `arm64-apple-ios`, install via `dpkg -i`, verify `launchd` spawns as `mobile` (UID 501) |
| LaunchDaemon Plists & RootHide `.deb` Packaging (`iphoneos-arm64e` + `iphoneos-arm64`) | `HOST_TESTED` | Deterministic `ar`/`tar.xz` `.deb` generated and statically verified (`verify_package.py`, `sh -n`, zero `var/jb` leakage in `arm64e`, zero Node/OpenCode/Codex deps) | Verify whether RootHide `launchd` auto-translates unprefixed plist `ProgramArguments` or requires `postinst` physical prefix rewrite |
| Authenticated IPC (`UnixDomainSocketIPCServer/Client`, `IPCAuthenticator`) | `HOST_TESTED` | Real `AF_UNIX` `0700`/`0600`, peer UID (`SO_PEERCRED`), protocol negotiation, HMAC challenge-response, 2 MiB cap, session rotation on restart | Verify `getpeereid`/`LOCAL_PEERPID` and XPC Mach service availability (`com.personalagent.agentd`) between `PersonalAgent.app` and `agentd` on RootHide |
| SQLite WAL + FTS5 Persistence (`SQLiteStore`) | `HOST_TESTED` | Verified `journal_mode=wal`, FTS5 index, 16-table schema, transactional rollback, close/reopen persistence | Verify SQLite WAL under iOS Data Protection (`AfterFirstUnlockThisDeviceOnly`) and first-unlock gating (Spec §19.1) |
| Keychain Storage (`AgentKeychainStore`) | `IMPLEMENTED` | Source implemented (`AfterFirstUnlockThisDeviceOnly`, delete-then-add) | Verify shared Keychain access group (`com.personalagent.shared`) between `PersonalAgent.app` and non-root `agentd` on vPhone |
| Flash Direct HTTPS/SSE API (`FlashDirectHTTPClient`) | `HOST_TESTED` | Live local TCP HTTP SSE streaming, `thinking.type=disabled` + `reasoning_effort=none`, hidden `reasoning_content` stripped, JSON decision stream gating | Measure real cloud Flash API TTFT / P50 / P95 latency from vPhone against live DeepSeek Flash endpoint |
| iOS 26 Public Frameworks (EventKit / AlarmKit / UserNotifications / App Intents) | `IMPLEMENTED` | Strict fail-closed adapters implemented; AlarmKit kept separate from system Clock alarms | Verify EventKit TCC behavior, iOS 26 AlarmKit authorization, and daemon-vs-app notification delivery on vPhone |
| OpenCode 2.6.7 & Codex CLI Isolation Audit | `IMPLEMENTED` (boundary locked) | `openCodeRunningProcesses == 0`, `codexRunningProcesses == 0`; Codex automated execution hard-disabled per Spec §11.5 | Empirically test `codex --version` / `app-server` and verify OS-level isolation boundary on vPhone before Phase 5 |
| vPhone Physical Non-Verifiable Boundaries | Documented | Explicitly flagged in evidence template | Physical screen luminance, physical speaker audio output, real battery life, thermal throttling, physical touch latency require real iPhone hardware (Phase 6) |

## 2. Phase 1: Native Chat & Lightweight System Operations MVP

| Phase 1 Capability / Deliverable | Status | Historical Evidence | iOS 26.6.2 (23G90) Gap |
|---|---|---|---|
| Native SwiftUI Liquid Glass Client (`App/`) | `IMPLEMENTED` | Adapted from BridgeChat v0.5.0 (`codex/bridgechat-markdown` + `ios26-layout`) | Compile on `macos-26` (`Xcode_26.2.app`) via `build-ios26-app.yml`, verify `glassEffect` symbols via `nm -u` & UI on vPhone |
| Unified `agentd` + `agent-execd` + All 16 IPC Methods | `HOST_TESTED` | Full end-to-end tests across all 16 methods over real Unix sockets | Install & run as `mobile` daemon on vPhone |
| Unique `ReplyCoordinator` & 1,000x Dedup | `HOST_TESTED` | 1,000 duplicate `SubmitMessage` & 1,000 duplicate Inbox -> 0 dupes | Re-verify across vPhone suspend/resume & snapshot rollback |
| `PolicyEngine` (P0–P3, Pre-Auth, Single-Use HMAC Permits, Privacy Gate) | `HOST_TESTED` | Full negative security matrix passed (`SecurityTests`) | Verify real lock screen status feed (`SBLockScreenManager` / notifyd) on iOS 26 |
| `SemanticSafetyGuard` (540+ Chinese Safety Cases) | `HOST_TESTED` | 0 unauthorized side effects across 540+ adversarial cases | Combine with live DeepSeek Flash prompt accuracy eval (target >= 98% intent/param accuracy, 0 unauthorized writes) |
| 1. `device.info` | `HOST_TESTED` | `20B101` | Run live on vPhone 23G90 for `VPHONE_VERIFIED` |
| 2. `settings.get` / `settings.set` (`brightness`) | `FIXTURE_TESTED` | `20B101` (`BrightnessSystemClient`) | Build & verify iOS 26 native settings helper on vPhone (physical backlight requires physical iPhone) |
| 3. `settings.get` / `settings.set` (`volume`) | `IMPLEMENTED` / `UNAVAILABLE` on 23G90 | `20B101` (`AVSystemController`) | Build & verify iOS 26 native helper independently from `brightness` |
| 4. `settings.get` / `settings.set` (`low_power`) | `IMPLEMENTED` / `UNAVAILABLE` on 23G90 | `20B101` (`ellekit.springboard`) | Re-verify `_PMLowPowerMode` ABI on iOS 26 SpringBoard |
| 5. `settings.get` / `settings.set` (`orientation_lock`) | `IMPLEMENTED` / `UNAVAILABLE` on 23G90 | `20B101` (`ellekit.springboard`) | Re-verify `SBOrientationLockManager` ABI on iOS 26 SpringBoard |
| 6. Network Read-Only (`wifi`, `bluetooth`, `airplane`) | `IMPLEMENTED` / writes `P3` disabled | `20B101` read-only | Re-verify read-only paths on iOS 26; writes remain permanently disabled |
| 7. `weather.current` / `weather.forecast` | `IMPLEMENTED` | `20B101` (Open-Meteo) | Verify with explicit location/network authorization on vPhone |
| 8. `alarms.list` (`assistant_alarmkit` vs `system_clock`) | `IMPLEMENTED` | `20B101` (`MobileTimer`) | Verify iOS 26 AlarmKit & MobileTimer separately on vPhone |
| 9. `calendar.events` (EventKit) | `IMPLEMENTED` | `20B101` (`EKEventStore`) | Verify EventKit TCC authorization on iOS 26 |
| 10. `reminders.list` (EventKit / ReminderKit) | `IMPLEMENTED` | `20B101` (`REMStore`) | Verify iOS 26 EventKit vs ReminderKit behavior on vPhone |
