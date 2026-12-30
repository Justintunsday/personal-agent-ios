# Build, Test & RootHide Deployment Guide (Phase 0–6 Ready)

## 1. Host Build & Automated Test Verification (Ubuntu 24.04 / macOS + Swift 6.0+)

### Prerequisites
- Linux (Ubuntu 24.04): `libsqlite3-dev`, `libcurl4-openssl-dev`, `libxml2-dev`, Swift 6.0.3+, Python 3.10+, `clang`
- macOS: Xcode 16+ (or Xcode 26.2 for iOS 26 Liquid Glass compilation), Python 3.10+

### Build Core Libraries & Daemons (`agentd`, `agent-execd`)
```bash
swift build
```

### Run All 6 Automated Swift Test Suites (71 Tests), Privacy Audit & Packaging/Tooling Tests (6 Tests)
```bash
swift test
python3 scripts/privacy_and_repo_audit.py
python3 -m unittest discover -s Tests/Fixtures -v
```
Suites covered:
1. `PersonalAgentUnitTests` (39 tests): Crypto NIST/RFC4231 vectors, RootHide `.jbroot` discovery, path traversal/symlink escape blocking, 8-flag `CapabilityRegistry` granularity, Flash thinking-off + SSE reasoning filter, `ios-control-bridge.result.v1`, `POSIXSubprocessRunner`, `ObjectReferenceStore`, `ConversationSummarizer`, **21 BridgeChat CommonMark/GFM `MarkdownDocument` tests**, Phase 4 `IRB1WireCodec` / `VisualObservationGuard` / `OpenCodeSupervisor` / `RestrictedMCPProxy`, Phase 5 `CodexEntitlementAuditor` / `CodexWireProtocol` / `CodexExecutionGateway` / `SystemEntryGateway` / `LocalModelRuntimeGateway`, and **Phase 6 Visual Edge (UTF-16 Emoji/Chinese, resize, focus loss, occlusion, cancel) + Spec §27.5 Data Privacy Audit** tests.
2. `PersonalAgentIntegrationTests` (10 tests): All 16 Spec §6.5 IPC methods over live authenticated Unix Domain Sockets + SQLite WAL/FTS5, live local TCP HTTP SSE streaming server, real multi-process `agentd -> agent-execd` IPC, Phase 2 L2 multi-step workflow acceptance tests, and 4 Phase 3 real-HTTP Mock `dots-bridge` end-to-end tests.
3. `PersonalAgentSecurityTests` (10 tests): P3 forbidden tools, read-only network writes, out-of-range params, HMAC permit tampering/replay/expiry/generation-rotation, lock screen write block, pre-auth revocation, P2 sensitive write approval-only & pre-auth rejection, authorized-root `files.list`/`files.read` traversal & symlink-escape defense-in-depth, provider consent & switch check, embedded secret local pre-flight block, unauthenticated IPC rejection, Phase 3–4 Indirect Prompt Injection Adversarial Matrix, and Phase 5 Mach-O embedded entitlement scanning + Siri Native Bridge approval & lock-screen security tests.
4. `PersonalAgentSemanticsTests` (2 tests): Spec §9.3 mandatory cases + **540+ Chinese adversarial safety utterances** across all 12 categories asserting **0 unauthorized side effects**.
5. `PersonalAgentRecoveryTests` (8 tests): **1,000 duplicate `SubmitMessage` submissions**, **1,000 duplicate Inbox events**, late reply after cancel protection, crash/restart `Running -> Unknown` recovery, RootHide bootstrap change detection, Spec §15.2 `UnknownReconciler`, Spec §17.6 weekday 22:00 volume <= 25% `PreAuthorizationRuleRunner`, plus **Phase 6 post-approval parameter tampering, expired approval, mid-task authorization revocation, out-of-order inbox events, and 200-cycle accelerated endurance stress (4 daemon restarts)**.
6. `PersonalAgentDeviceFixtureTests` (2 tests): All 3 Spec §26 Phase 1 core demo scenarios with isolated fixture `iosctl` (strictly tagged `FIXTURE_TESTED`/`HOST_TESTED`), readback drift downgrade, timeout `Unknown`, and host latency baseline.

### Run Local Daemon Smoke, Multi-Process Broker & Phase 0 Probe
```bash
STATE_DIR=$(mktemp -d)
.build/debug/agentd --state-dir "$STATE_DIR" --smoke
.build/debug/agent-execd --state-dir "$STATE_DIR" --smoke
.build/debug/agentd --state-dir "$STATE_DIR" --probe
# Cross-process broker mode:
# .build/debug/agent-execd --state-dir "$STATE_DIR" --generation-id gen_shared &
# .build/debug/agentd --state-dir "$STATE_DIR" --generation-id gen_shared --execd-socket "$STATE_DIR/run/agent-execd.sock"
```

### Run Reproducible Host Latency Benchmark
```bash
python3 Benchmarks/benchmark_harness.py --agentd .build/debug/agentd --iterations 20
```

## 2. iOS 26 Liquid Glass App & RootHide `.deb` Build (macOS 26 / GitHub Actions)

Trigger `.github/workflows/build-ios26-app.yml` (runs on `macos-26` with `Xcode_26.2.app`) or run locally on macOS 26:
```bash
python3 scripts/build_ios_app.py --platform device --scheme roothide --require-liquid-glass
python3 scripts/build_ios_app.py --platform device --scheme rootless --require-liquid-glass
```
What this verifies automatically:
- Compiles `PersonalAgent.app` with `-D PERSONAL_AGENT_IOS26` (Liquid Glass + `AppIntents` + `LiveActivityController`) and embeds `PlugIns/PersonalAgentWidgets.appex` (`WidgetKit` + `ActivityKit` Dynamic Island + iOS 26 `AlarmKit` Live Activity).
- Verifies linked `glassEffect`/`GlassEffectContainer` symbols (`nm -u`), `vtool -show-build` SDK 26 on both `PersonalAgent` and `PersonalAgentWidgets`, and `otool -L` linkage for `AppIntents`, `WidgetKit`, `ActivityKit`, and weak-linked `AlarmKit`.
- Compiles `agentd`, `agent-execd`, `agentd-launcher`, `agent-execd-launcher` for `arm64-apple-ios`.
- Signs inside-out (`PersonalAgentWidgets.appex` first, then `PersonalAgent.app`) with least-privilege entitlements (`container-required = false` for daemons) and packages both:
  - RootHide: `com.personalagent.ios_0.7.0-ios26-native_iphoneos-arm64e.deb` (unprefixed layout, zero `var/jb` paths)
  - Rootless: `com.personalagent.ios_0.7.0-ios26-native_iphoneos-arm64.deb` (`var/jb/` layout)
- Runs `Packaging/RootHide/verify_package.py` checking Debian archive integrity, non-root `UserName=mobile` LaunchDaemons, `sh -n` maintainer scripts, zero `node26`/`opencode`/`codex` dependencies, and Mach-O `arm64` / `PLATFORM_IOS` headers.

### Theos Alternative for C Launchers
```bash
THEOS=~/theos make -C Packaging/TheosLauncher FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
THEOS=~/theos make -C Packaging/TheosLauncher FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
```

## 3. One-Shot Target vPhone Installation & Acceptance Procedure (Phase 0–6 Consolidated)

> **Important**: Never test RootHide binaries by manually copying them to `/var/mobile` (trustcache & entitlements will not apply). Always install via `dpkg -i`.

1. Verify architecture on vPhone (iOS 26.6.2 RootHide):
   ```sh
   dpkg --print-architecture   # Expect: iphoneos-arm64e
   ```
2. Install the RootHide `.deb` downloaded from GitHub Actions `personal-agent-ios26-artifacts`:
   ```sh
   dpkg -i com.personalagent.ios_0.7.0-ios26-native_iphoneos-arm64e.deb
   ```
3. Run the **turnkey one-shot acceptance collector** (automatically executes `agentd --probe`, `agentd --smoke`, and `agent-execd --smoke` strictly as UID 501 `mobile`, audits LaunchDaemons & Codex §11.5 Mach-O entitlements, runs `Benchmarks/benchmark_harness.py`, and generates Spec §28 JSON + Spec §32 9-section Markdown):
   ```sh
   python3 scripts/vphone_one_shot_verify.py \
     --mode live-device \
     --device-kind vphone \
     --deb com.personalagent.ios_0.7.0-ios26-native_iphoneos-arm64e.deb \
     --output-json Evidence/vphone-evidence.json \
     --output-md Evidence/vphone-report.md
   ```
   *(On Ubuntu/macOS hosts, `--mode dry-run-host` exercises the identical pipeline and strictly marks output `HOST_TESTED` — never `VPHONE_VERIFIED` or `DEVICE_VERIFIED`.)*
4. Or run individual checks manually as **`mobile` (UID 501)** (NEVER root):
   ```sh
   su mobile -c "$(jbroot /)/usr/libexec/personal-agent/agentd-launcher --probe" > phase0-vphone-probe.json
   su mobile -c "$(jbroot /)/usr/libexec/personal-agent/agentd-launcher --smoke"
   ```
5. Run the privacy audit before committing any generated report to git:
   ```sh
   python3 scripts/privacy_and_repo_audit.py
   ```
6. See `Evidence/PHASE6_OFFLINE_STABILITY_AND_RUNBOOK.md` for the full consolidated vPhone + physical iPhone one-shot checklist.
