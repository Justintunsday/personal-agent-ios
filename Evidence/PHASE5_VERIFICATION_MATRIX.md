# Phase 5 Verification Matrix, Dual-Platform CI Evidence & Honest Device Gap Report

> **Honesty Rule (Spec §0.3 #5, #6, #17 & §28)**:
> Automated unit/integration/security tests ran on Ubuntu 24.04 Linux x86_64 (`Swift 6.0.3`) and Ubuntu 24.04 GitHub Actions runners (`HOST_TESTED` / `FIXTURE_TESTED`).
> Cross-compilation of `PersonalAgent.app` (iOS 26 Liquid Glass), `agentd`, `agent-execd`, Mach-O launchers, `.ipa`, RootHide `iphoneos-arm64e.deb`, and Rootless `iphoneos-arm64.deb` passed on GitHub Actions `macos-26` + `Xcode_26.2.app` (`BUILD_PASSED` — explicitly `UNVERIFIED ON DEVICE`).
> **Zero items are claimed as `VPHONE_VERIFIED` or `DEVICE_VERIFIED`.**

## 1. Phase 5 Capabilities & Isolation Mechanisms

| Phase 5 Mechanism / Capability | Status | Offline / Host / CI Evidence | Remaining Target Device Gap (vPhone iOS 26.6.2 / Physical iPhone) |
|---|---|---|---|
| `CodexEntitlementAuditor` (Spec §11.5 XML & Mach-O Raw-Byte Scanner) | `HOST_TESTED` | Scans XML plists and raw Mach-O bytes (NUL-byte-safe `Data.range(of:)`) for `platform-application`, `com.apple.private.security.no-sandbox`, `storage.AppBundles`, `storage.AppDataContainers`; rejects auto-exec even if UID 501 or `enforceableOSIsolationProven=true` when dangerous keys exist (`Phase5CodexAndSystemEntryTests`, `Phase5CodexIsolationTests`) | Run against real community RootHide `codex` binary on vPhone and empirically test OS-level access isolation against unrelated AppDataContainers/Keychain/daemons |
| `CodexExecutionGateway` & `CodexWireProtocol` (Spec §11.4, §11.5) | `HOST_TESTED` / `FIXTURE_TESTED` | Formats JSON-RPC 2.0 NDJSON for all 6 App Server methods (`initialize`, `thread/start`, `thread/resume`, `thread/read`, `turn/start`, `turn/interrupt`); blocks `allowGitPush`/`allowMergePR`/`allowCreatePublicRepo`/`allowReleasePublish` and workspace escapes; falls back to `CodexReviewableTaskBundle` with **0 spawned processes** when isolation is unproven; executes mock `codex exec --json` in `0700` isolated HOME with sanitized env ONLY when proven isolated, recording `localTaskID <-> (threadID, turnID)` mapping (`Phase5CodexAndSystemEntryTests`) | Verify real native Rust `codex app-server` & `codex exec --json` cold start, peak RSS, and real git repo workflow on vPhone (only after §11.5 isolation proof) |
| `SystemEntryGateway` (Siri Native Bridge, App Intents, Shortcuts, Widget, Live Activity) | `HOST_TESTED` | Routes every invocation strictly through `agentd` (`routedViaAgentd=true`, `directRootBackendUsed=false`, ZERO direct root OpenCode bypass); unlocked Siri P1 writes pause with `requiresAppOpenForApproval=true` & persisted `ApprovalRequestRecord`; locked-screen Siri P1 writes are denied outright with 0 receipts and privacy-redacted `lockScreenSafeSummary`; `buildLiveActivitySnapshot()` keeps lock-screen text free of private user/medical details (`Phase5CodexAndSystemEntryTests`, `Phase5CodexIsolationTests`) | Register real `AppIntents`, `WidgetKit`, `ActivityKit` Live Activity extensions and test live Siri Native Bridge hook on iOS 26.6.2 vPhone |
| `LocalModelRuntimeGateway` (Spec §4.3, §31 Honesty Boundary) | `HOST_TESTED` | Distinguishes `.unconfigured`, `.unverifiedOnDevice`, `.memoryBudgetExceeded` (`>1024 MB`), and `.ready`; permits ONLY explicit deterministic P0 offline reads (`device.info`) in `localOnly` mode while honestly refusing arbitrary offline NLU (`Phase5CodexAndSystemEntryTests`) | Benchmark real MLX/llama.cpp on-device model memory, thermal pressure, and structured JSON accuracy on physical iPhone |
| `SettingsAndModelsView` Phase 3–5 Controls | `BUILD_PASSED` (macOS 26 CI) | Added Dot Keychain configuration, Quiet Hours toggle, and Phase 3–5 executor/system-entry/local-model isolation status rows; zero iOS-unavailable APIs | Visual Liquid Glass layout & Keychain read/write verification on vPhone iOS 26.6.2 |

## 2. Dual-Platform CI & Local Test Verification Evidence (2026-12-29)

- **GitHub Actions `macos-26` + `Xcode_26.2.app` (`iPhoneOS 26.2 SDK`)**:
  - Run `52535901402` (`8853d0c`): **`success` (`BUILD_PASSED`, `UNVERIFIED ON DEVICE`)**
  - Verified `PersonalAgent.app` Liquid Glass symbols (`nm -u`) + `vtool -show-build` SDK 26 + signed `agentd`, `agent-execd`, Mach-O launchers, `.ipa`, RootHide `iphoneos-arm64e.deb`, Rootless `iphoneos-arm64.deb` (`personal-agent-ios26-artifacts`, `18,996,087 bytes`).
- **GitHub Actions `ubuntu-24.04` Swift 6 CI**:
  - Run `52535901472` (`8853d0c`): **`success`**
- **Local Ubuntu 24.04 Swift 6.0.3 Full Phase 0–5 Run**:
  - `swift test`: **66 / 66 passed, 0 failures** (`15.822s`)
    - `PersonalAgentUnitTests`: 37 tests (`UnitTests` 7 + `Phase2UnitTests` 3 + `MarkdownDocumentTests` 21 + `Phase4VisualAndOpenCodeTests` 3 + `Phase5CodexAndSystemEntryTests` 3)
    - `PersonalAgentIntegrationTests`: 10 tests (`IntegrationTests` 2 + `Phase2WorkflowAndMultiProcessTests` 4 + `Phase3DotGatewayTests` 4)
    - `PersonalAgentSecurityTests`: 10 tests (`SecurityTests` 5 + `Phase2SecurityTests` 2 + `Phase3Phase4AdversarialTests` 1 + `Phase5CodexIsolationTests` 2)
    - `PersonalAgentSemanticsTests`: 2 tests (540+ Chinese safety utterances)
    - `PersonalAgentRecoveryTests`: 5 tests
    - `PersonalAgentDeviceFixtureTests`: 2 tests
  - `Tests/Fixtures/test_packaging.py`: **3 / 3 passed** (`0.083s`)
  - `Packaging/RootHide/package_deb.py --version 0.5.0-phase5` + `verify_package.py`: Both `iphoneos-arm64e` (RootHide) & `iphoneos-arm64` (Rootless) static checks passed (`UNVERIFIED_ON_DEVICE`).
  - `agentd --probe`: `capabilities=37`, `journal=wal`, `RSS=31.22 MB`, `openCodeRunningProcesses=0`, `codexRunningProcesses=0`.
  - `Benchmarks/benchmark_harness.py` (n=20, Linux x86_64): `P50=40.05 ms`, `P90=45.44 ms`, `P95=136.79 ms`, `Max=205.75 ms`, `error_rate=0.0`.
