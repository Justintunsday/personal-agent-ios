# Build, Test & RootHide Deployment Guide (Phase 0–4)

## 1. Host Build & Automated Test Verification (Ubuntu 24.04 / macOS + Swift 6.0+)

### Prerequisites
- Linux (Ubuntu 24.04): `libsqlite3-dev`, `libcurl4-openssl-dev`, `libxml2-dev`, Swift 6.0.3+, Python 3.10+, `clang`
- macOS: Xcode 16+ (or Xcode 26.2 for iOS 26 Liquid Glass compilation), Python 3.10+

### Build Core Libraries & Daemons (`agentd`, `agent-execd`)
```bash
swift build
```

### Run All 6 Automated Swift Test Suites (61 Tests) & Packaging Tests (3 Tests)
```bash
swift test
python3 -m unittest discover -s Tests/Fixtures -v
```
Suites covered:
1. `PersonalAgentUnitTests` (34 tests): Crypto NIST/RFC4231 vectors, RootHide `.jbroot` discovery, path traversal/symlink escape blocking, 8-flag `CapabilityRegistry` granularity, Flash thinking-off + SSE reasoning filter, `ios-control-bridge.result.v1` exit-code & readback tolerance checks, `POSIXSubprocessRunner`, `ObjectReferenceStore`, `ConversationSummarizer`, **21 BridgeChat CommonMark/GFM `MarkdownDocument` tests**, plus **Phase 4 `IRB1WireCodec`**, **`VisualObservationGuard` (Spec §18.2–§18.4)**, **`OpenCodeSupervisor`**, and **`RestrictedMCPProxy`** tests.
2. `PersonalAgentIntegrationTests` (10 tests): All 16 Spec §6.5 IPC methods over live authenticated Unix Domain Sockets + SQLite WAL/FTS5, live local TCP HTTP SSE streaming server, real multi-process `agentd -> agent-execd` IPC, Phase 2 L2 multi-step workflow acceptance tests, and **4 Phase 3 real-HTTP Mock `dots-bridge` end-to-end tests** (concurrent Flash chat unblocked while Dot waits, daemon restart recovery + ACK outage 0-duplicate dedup, late reply after cancel protection, outbound privacy/secret blocking, untrusted Dot reply isolation & Quiet Hours).
3. `PersonalAgentSecurityTests` (8 tests): P3 forbidden tools, read-only network writes, out-of-range params, HMAC permit tampering/replay/expiry/generation-rotation, lock screen write block, pre-auth revocation, P2 sensitive write approval-only & pre-auth rejection, authorized-root `files.list`/`files.read` traversal & symlink-escape defense-in-depth, provider consent & switch check, embedded secret local pre-flight block, unauthenticated IPC rejection, and **Phase 3–4 Indirect Prompt Injection Adversarial Matrix** (0 unauthorized local side effects, 0 idle OpenCode/Codex processes).
4. `PersonalAgentSemanticsTests` (2 tests): Spec §9.3 mandatory cases + **540+ Chinese adversarial safety utterances** across all 12 categories asserting **0 unauthorized side effects**.
5. `PersonalAgentRecoveryTests` (5 tests): **1,000 duplicate `SubmitMessage` submissions** (0 duplicate writes/replies, 1 model call), **1,000 duplicate Inbox events**, late reply after cancel protection, crash/restart `Running -> Unknown` recovery, RootHide bootstrap change detection, Spec §15.2 `UnknownReconciler`, and Spec §17.6 weekday 22:00 volume <= 25% `PreAuthorizationRuleRunner`.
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
- Compiles `PersonalAgent.app` with `-D PERSONAL_AGENT_IOS26` and checks linked `glassEffect`/`GlassEffectContainer` symbols (`nm -u`) and `vtool -show-build` SDK 26.
- Compiles `agentd`, `agent-execd`, `agentd-launcher`, `agent-execd-launcher` for `arm64-apple-ios`.
- Signs executables with least-privilege entitlements (`container-required = false` for daemons) and packages both:
  - RootHide: `com.personalagent.ios_0.1.0-phase1_iphoneos-arm64e.deb` (unprefixed layout, zero `var/jb` paths)
  - Rootless: `com.personalagent.ios_0.1.0-phase1_iphoneos-arm64.deb` (`var/jb/` layout)
- Runs `Packaging/RootHide/verify_package.py` checking Debian archive integrity, non-root `UserName=mobile` LaunchDaemons, `sh -n` maintainer scripts, zero `node26`/`opencode`/`codex` dependencies, and Mach-O `arm64` / `PLATFORM_IOS` headers.

### Theos Alternative for C Launchers
```bash
THEOS=~/theos make -C Packaging/TheosLauncher FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
THEOS=~/theos make -C Packaging/TheosLauncher FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
```

## 3. Target vPhone Installation & Phase 0 Acceptance Procedure

> **Important**: Never test RootHide binaries by manually copying them to `/var/mobile` (trustcache & entitlements will not apply). Always install via `dpkg -i`.

1. Verify architecture on vPhone (iOS 26.6.2 RootHide):
   ```sh
   dpkg --print-architecture   # Expect: iphoneos-arm64e
   ```
2. Install the RootHide `.deb`:
   ```sh
   dpkg -i com.personalagent.ios_0.1.0-phase1_iphoneos-arm64e.deb
   ```
3. Run Phase 0 baseline probe as **`mobile` (UID 501)** (NEVER root):
   ```sh
   su mobile -c "$(jbroot /)/usr/libexec/personal-agent/agentd-launcher --probe" > phase0-vphone-probe.json
   ```
4. Verify `launchd` service status (`UserName=mobile`) and run `--smoke`:
   ```sh
   su mobile -c "$(jbroot /)/usr/libexec/personal-agent/agentd-launcher --smoke"
   ```
5. Record concrete results, artifact SHA-256, OS Build, UID, and unverified boundaries into `Evidence/` following `Evidence/device-verification-template.json`.
