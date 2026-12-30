# Phase 6 Offline Stability Evidence & One-Shot vPhone / Physical-iPhone Acceptance Runbook

> **Honesty Rule (Spec §0.3 #5, #6, #17 & §28)**:
> All tests, endurance runs, benchmarks, and dry-run verification outputs documented here were executed on **Ubuntu 24.04 Linux x86_64 (`Swift 6.0.3`)** and **GitHub Actions (`ubuntu-24.04` + `macos-26` / `Xcode_26.2.app`)**.
> Every offline verification result is strictly classified as **`HOST_TESTED`**, **`FIXTURE_TESTED`**, or **`BUILD_PASSED`** (`UNVERIFIED ON DEVICE`).
> **Zero capabilities are claimed as `VPHONE_VERIFIED` or `DEVICE_VERIFIED` until the one-shot target device runbook below executes on real iOS hardware / vPhone.**

---

## 1. Phase 6 Offline Stability, Security, Visual Edge & Privacy Evidence (`HOST_TESTED`)

| Verification Area (Spec Ref) | Status | Automated Verification & Metrics (2026-12-29, Linux x86_64) | Real-Device Verification Deferred to One-Shot Runbook |
|---|---|---|---|
| **Post-Approval Parameter Tampering & Approval Expiry** (Spec §17.7, §27.2) | `HOST_TESTED` | Dual-layer defense verified in `Phase6ReliabilityAndStabilityTests`: (1) Mutating `brightness` from `0.40` -> `0.95` on re-evaluation with an existing `ApprovalRequestRecord` is rejected by `PolicyEngine` (`approval_mismatch_or_expired`); (2) Mutating parameters after minting a valid HMAC `SingleUsePermit` is rejected by `ExecutionBrokerEngine` (`permit_params_mutated`, 0 side effects); (3) Expired `ApprovalRequestRecord` throws `approval_expired`, transitions record to `.expired`, and records 0 receipts. | Re-confirm live `agentd -> agent-execd` multi-process IPC permit validation as UID 501 `mobile` on vPhone. |
| **Mid-Task Authorization Revocation, Out-of-Order Inbox & Respring Tracking** (Spec §27.2, §27.3) | `HOST_TESTED` | Revoking `ProviderDataAuthorization` blocks subsequent cloud sharing immediately (`provider_not_authorized`); out-of-order external Inbox events (`seq 5` before `seq 3` + replays) deduplicate with 0 duplicate inserts and monotonic cursor `MAX = 5`; `RootHideEnvironmentTracker` detects `.jbroot-AAA111 -> .jbroot-BBB222` prefix rotation and flags `requiresTaskReconciliation = true`. | Real Respring / `sbreload` / vPhone snapshot rollback on iOS 26.6.2 RootHide. |
| **Accelerated 200-Cycle Endurance & Daemon Restart Stress** (Phase 6 offline prep) | `HOST_TESTED` | 4 simulated daemon restarts × 50 end-to-end cycles = **200 continuous cycles** (conversations, messages, FTS5 memory CRUD, SQLite WAL reopen, `ReplyCoordinator` uniqueness): **0 duplicate replies**, **0 idle OpenCode/Codex processes**, `rss_start=42.51 MB -> rss_end=46.45 MB (delta=+3.94 MB)` across 200 cycles (`20.6s`). | Real 24h / 72h vPhone & physical iPhone memory, battery, wakeups, and thermal regression. |
| **Visual Edge Cases: UTF-16 Emoji/Chinese, Resize, Focus Loss, Occlusion & Cancel** (Spec §27.4) | `HOST_TESTED` | `Phase6VisualEdgeAndPrivacyTests` verified: portrait->landscape resize invalidates prior observation (`stale_observation`); `insert_text` allows exact 512 surrogate-pair Emoji (`1024` UTF-16 code units) and rejects 513 (`1026` UTF-16 code units, `text_too_long`); Chinese text verified; focus loss & background app switch block actions (`focus_lost`, `foreground_app_mismatch`); occluding menu keeps post-action result `.submittedUnverified` (never falsely verified); cancelled lease permanently rejects replay (`disconnected_no_replay`). | Real `iOSRemoteBridge` TCP+TLS+`IRB1` stream, real iOS keyboard/IME, and real target app foreground/rotation behavior on vPhone iOS 26.6.2. |
| **Multi-Channel Data Privacy & Repository Leak Audit** (Spec §14.2–§14.4, §27.5) | `HOST_TESTED` | `SecretRedactor` scrubs and pre-flight blocks PEM keys, `sk-` API keys, GitHub PATs (`gh[pousr]_...`), AWS keys (`AKIA...`), Google API keys (`AIza...`), JWTs, and Bearer tokens; all `isHardBlockedForExternalSharing` categories rejected even if present in grants; `ContextBuilder` strips local-only/private memories from external context; `scripts/privacy_and_repo_audit.py` enforces **0 secrets/DBs/raw screenshots** in Git & CI. | Inspect real device logs, CrashReporter dumps, and `Evidence/` exports after live vPhone run. |
| **Turnkey One-Shot Acceptance Pipeline Dry-Run** (Spec §28, §32) | `HOST_TESTED` | `scripts/vphone_one_shot_verify.py --mode dry-run-host` tested end-to-end (`Tests/Fixtures/test_phase6_tooling.py`): runs `agentd --smoke`, `agent-execd --smoke`, `agentd --probe`, Codex §11.5 Mach-O entitlement scan, and `Benchmarks/benchmark_harness.py`; emits Spec §28 20-field JSON + Spec §32 9-section Markdown; strictly enforces `status = HOST_TESTED` on non-iOS hosts (never fakes `VPHONE_VERIFIED`/`DEVICE_VERIFIED`). | Execute `--mode live-device --device-kind vphone` on real vPhone iOS 26.6.2. |

### Automated Suite Summary (Ubuntu 24.04, Swift 6.0.3, 2026-12-29)
- **`swift test`**: **71 / 71 passed, 0 failures** (`37.964s`)
  - `PersonalAgentUnitTests`: 39 tests (Core + Markdown 21 + Phase 4 + Phase 5 + Phase 6 Visual Edge & Privacy)
  - `PersonalAgentIntegrationTests`: 10 tests (16 IPC methods, SSE, multi-process `agentd -> agent-execd`, L2 workflows, Phase 3 real-HTTP Mock `dots-bridge`)
  - `PersonalAgentSecurityTests`: 10 tests (P0–P3, HMAC permits, lock screen, authorized file roots, indirect prompt injection matrix, Codex Mach-O entitlement audit & Siri security)
  - `PersonalAgentSemanticsTests`: 2 tests (540+ Chinese adversarial safety utterances, 0 unauthorized side effects)
  - `PersonalAgentRecoveryTests`: 8 tests (1,000 duplicate messages, 1,000 duplicate inbox, crash recovery, `UnknownReconciler`, `PreAuthorizationRuleRunner`, Phase 6 tampering/expiry/revocation/endurance)
  - `PersonalAgentDeviceFixtureTests`: 2 tests (3 core Phase 1 scenarios with isolated fixture + host latency baseline)
- **`python3 -m unittest discover -s Tests/Fixtures -v`**: **6 / 6 passed** (`test_packaging.py` 3 + `test_phase6_tooling.py` 3)
- **`python3 scripts/privacy_and_repo_audit.py`**: **0 findings (`passed: true`)**
- **Host Performance Baselines (`HOST_TESTED`, non-iOS)**:
  - `agentd --probe`: `capabilitiesTotal=37`, `sqliteJournalMode=wal`, `RSS=35.34 MB`, `openCodeRunningProcesses=0`, `codexRunningProcesses=0`
  - `DeviceFixtureTests` (`n=50`): `T1_persist_P50=1.53 ms`, `T10_total_P95=90.71 ms`
  - `Benchmarks/benchmark_harness.py` (`n=20`): `P50=36.82 ms`, `P90=42.71 ms`, `P95=45.58 ms`, `Max=89.42 ms`, `error_rate=0.0`
  - `Phase6ReliabilityAndStabilityTests` (`200 cycles, 4 daemon restarts`): `rss_start=42.51 MB`, `rss_end=46.45 MB`, `delta=+3.94 MB`

---

## 2. Consolidated One-Shot vPhone (iOS 26.6.2 RootHide) Acceptance Runbook

When your vPhone (`iOS 26.6.2`, `iphoneos-arm64e`, RootHide) is online, execute all phases (Phase 0 -> Phase 6) in one consolidated session:

### Step A: Download CI Build Artifacts & Verify Checksums
1. Download `personal-agent-ios26-artifacts` from the latest green `Build iOS 26 Liquid Glass App & RootHide Package` GitHub Actions run (`Justintunsday/personal-agent-ios`).
2. Copy the RootHide package and `.ipa` to the vPhone:
   - `com.personalagent.ios_0.7.0-ios26-native_iphoneos-arm64e.deb`
   - `PersonalAgent-0.7.0-roothide.ipa` (contains embedded `PlugIns/PersonalAgentWidgets.appex`)
3. Verify Debian architecture & install strictly via `dpkg -i` (NEVER copy binaries manually to `/var/mobile`):
   ```sh
   dpkg --print-architecture   # MUST output: iphoneos-arm64e
   dpkg -i com.personalagent.ios_0.7.0-ios26-native_iphoneos-arm64e.deb
   ```

### Step B: Run Turnkey One-Shot Automated Device Acceptance
Execute the consolidated collector on the vPhone (automatically drops privileges to UID 501 `mobile` for `agentd`, `agent-execd`, and benchmarks; checks LaunchDaemon `UserName=mobile`; scans Codex binary for Spec §11.5 dangerous entitlements; records SHA-256, OS version/build, RSS, idle process counts, and P50/P90/P95 latency):

```sh
python3 scripts/vphone_one_shot_verify.py \
  --mode live-device \
  --device-kind vphone \
  --deb com.personalagent.ios_0.7.0-ios26-native_iphoneos-arm64e.deb \
  --bench-iterations 20 \
  --output-json Evidence/vphone-ios26-evidence.json \
  --output-md Evidence/vphone-ios26-report.md
```

### Step C: Interactive & Subsystem Feature Checklist on vPhone (Phase 1–5 + iOS 26 Native Checks)
1. **Phase 0/1 Native Core, Liquid Glass UI & Native iOS 26 `AlarmKit` / `AppIntents` / `WidgetKit`**:
   - Launch `PersonalAgent.app` (signed via TrollStore/AppSync/Sileo as appropriate for vPhone); confirm iOS 26 Liquid Glass chrome renders cleanly and connects over protected Unix Domain Socket to non-root `agentd` (`ps aux | grep agentd` confirms UID `mobile`, `openCode=0`, `codex=0`).
   - Grant explicit Flash provider authorization in Settings & send a normal Chinese question -> confirm streaming SSE reply, `T1..T10` trace, and 0 unintended writes on Spec §9.3 advisory questions.
   - Verify EventKit (Calendar/Reminders), iOS 26 **`AlarmKit`** authorization & assistant-owned alarm create/readback/delete in Settings (note: AlarmKit firing requires Apple AlarmKit entitlement or jailbreak entitlement trust on vPhone; record exact authorization/error outcome honestly), **`AppIntents` / Shortcuts** (`AskPersonalAgentIntent`, `CheckPersonalAgentStatusIntent`, `OpenPersonalAgentIntent`), and **`PersonalAgentWidgets.appex`** (Home/Lock Screen status widget + Dynamic Island task Live Activity with strictly lock-screen-safe text).
   - Verify `settings.get` / `settings.set` (`brightness`, `volume`, `low_power`, `orientation_lock`) with mandatory independent readback (once `ios-control-bridge` iOS 26 port is installed); record exact pass/`UNAVAILABLE` per capability on real Build `23G90`.
2. **Phase 2 Multi-Step Workflows & Pre-Auth**:
   - Confirm L2 multi-step read+write pauses for single explicit confirmation card, and that tampering or expiry produces 0 side effects.
   - Confirm bounded P1 pre-auth rule (e.g., weekday 22:00 volume <= 25%) executes and does not fight manual user overrides.
3. **Phase 3 Async Dot Bridge**:
   - Configure real `dots-bridge` Cloud Run URL + bearer token in Keychain -> submit a long async task -> verify `WaitingExternal` -> force-kill & reopen `PersonalAgent.app` -> confirm single deduplicated final reply and monotonic cursor.
4. **Phase 4 Visual Automation & On-Demand OpenCode**:
   - With `iOSRemoteBridge` running, grant `DataCategory.screenshots` -> verify `IRB1` frame decode, `VisualObservationGuard` lease + stale-observation rejection, and post-action re-observation.
   - Trigger one explicit L3 `OpenCode` task -> verify concurrency=1, `0700` isolated workspace, restricted MCP allowlist, and **`ps aux` returns 0 OpenCode processes** after completion/idle timeout.
5. **Phase 5 Codex §11.5 Isolation Audit & System Entries**:
   - Review `codex_audit` in `Evidence/vphone-ios26-evidence.json`: if `platform-application` or `com.apple.private.security.no-sandbox` is present on community RootHide `codex`, keep automated Codex execution **DISABLED** and verify `CodexReviewableTaskBundle` handoff works cleanly.
   - Test Siri / Shortcuts / Widget / Live Activity entry routing strictly via `agentd` (confirm lock-screen privacy redaction and 0 direct root backend bypasses).
6. **Pre-Commit Privacy Gate**:
   - Run `python3 scripts/privacy_and_repo_audit.py` before committing `Evidence/vphone-ios26-evidence.json` and `Evidence/vphone-ios26-report.md` to ensure zero tokens, private logs, SQLite DBs, or raw screenshots are staged.

---

## 3. Physical iPhone Follow-Up (Capabilities vPhone Cannot Prove)

After `VPHONE_VERIFIED` is achieved on vPhone iOS 26.6.2, complete these physical-hardware-only checks to promote to `DEVICE_VERIFIED`:
1. Physical screen backlight luminance change (`settings.set brightness`) and audible speaker volume output (`settings.set volume`).
2. Physical touch injection / IME text entry under real display rotation and lock-screen transitions.
3. Real Wi-Fi / 5G cellular handoff, background wakeup, thermal state, and 24h / 72h battery drain regression.
4. Secondary compatibility smoke on Dopamine Rootless iOS 16.1.1 (`20B101`, `com.personalagent.ios_0.6.0-phase6-ready_iphoneos-arm64.deb`).
