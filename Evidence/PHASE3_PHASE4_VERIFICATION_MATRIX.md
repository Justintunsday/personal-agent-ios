# Phase 3 & Phase 4 Verification Matrix & Honest Device Gap Report

> **Honesty Rule (Spec §0.3 #5, #6, #17 & §28)**:
> All checks below were executed on an Ubuntu 24.04 Linux x86_64 host (`Swift 6.0.3`, SQLite WAL + FTS5) using a real local HTTP Mock `dots-bridge` process, real POSIX `posix_spawn` mock headless `opencode` subprocesses, and pure-Swift binary protocol/guard suites.
> Every item is strictly tagged with its true verification level (`IMPLEMENTED`, `BUILD_PASSED`, `HOST_TESTED`, `FIXTURE_TESTED`). **Zero items are claimed as `VPHONE_VERIFIED` or `DEVICE_VERIFIED`.**

## 1. Phase 3 (OpenAI Dot / `dots-bridge`) Capabilities & Reliability Mechanisms

| Phase 3 Mechanism / Capability | Status | Offline / Host / Fixture Evidence | Remaining Target Device & Cloud Gap |
|---|---|---|---|
| `DotsBridgeHTTPClient` (All 8 Spec §20.1 Routes) | `HOST_TESTED` / `FIXTURE_TESTED` | Verified `GET /health`, `GET /api/subscriptions`, `POST /api/messages` (HTTP 202), `GET /api/messages/{id}`, `GET /api/messages/{id}/responses`, `GET /api/received`, `GET /api/consumers/{id}`, `POST /api/consumers/{id}/ack` with Bearer auth, `DotNoRedirectDelegate` (`follow_redirects=False`), and `URLSession` cleanup (`Phase3DotGatewayTests`) | Verify real Cloud Run TLS endpoint, cold-start latency, and worker persistence on live `dots-bridge` deployment |
| `DotSyncCoordinator` Outbox-First Idempotent Submission | `FIXTURE_TESTED` | Persists SQLite v3 Outbox + stable idempotency key before HTTP submit; strictly separates `delivery_status` (`queued`/`accepted`) from `reply_status` (`pending`/`replied`) so HTTP 202 NEVER fabricates completion; captures segmented `DotLatencyBreakdown` (`submitAcceptedMs`, `firstProgressMs`, `finalReplyMs`) | Verify end-to-end delivery under real mobile cellular/Wi-Fi handoff & Cloud Run retry |
| Non-Blocking Concurrent Flash Chat While Dot Waits | `FIXTURE_TESTED` | Submitted Dot task (`WaitingExternal`) and immediately ran ordinary Flash chat in the **same conversation** with zero conversation-slot blocking (`Phase3DotGatewayTests`) | Verify concurrent UI streaming and live task card refresh on iOS 26 vPhone |
| Daemon Restart Recovery + ACK-Failure Zero-Duplicate Dedup | `FIXTURE_TESTED` | Simulated full daemon restart on on-disk SQLite WAL DB (`schema v3` `dot_consumer_cursors`), simulated HTTP 503 ACK outage, re-synced redelivered `reply` + `push` messages: **0 duplicate final replies, 0 duplicate proactive push messages** (`Phase3DotGatewayTests`) | Verify real `launchd` SIGTERM/restart and iOS background task wake recovery on vPhone |
| Late Dot Reply After `CancelTask` Protection | `FIXTURE_TESTED` | `CancelTask` marks `remoteStopConfirmed = false` (Spec §21.1 honesty), commits cancellation notice; subsequent late `reply` from bridge is dropped (`lateReplyIgnoredCount = 1`) and never overwrites final response (`Phase3DotGatewayTests`) | Verify real Dot webhook cancellation/supersede behavior on live service |
| Outbound Privacy Gate, Untrusted Reply Isolation & Quiet Hours | `FIXTURE_TESTED` | Unconsented Dot submit, embedded API key (`sk-live-...`), and `localOnly` all blocked with **0 requests reaching bridge**; Dot reply suggesting `settings.set`/`reminders.create` produces **0 local broker receipts** and appends Spec §11.6 isolation notice; Quiet Hours (23:00–07:00) suppresses night alerts and keeps lock-screen preview privacy-safe (`Phase3DotGatewayTests`) | Verify live UNUserNotificationCenter lock-screen redaction and APNs/local scheduling on iOS 26 |

## 2. Phase 4 (`iOSRemoteBridge` Visual Guard & `OpenCode CLI` Headless + Restricted MCP)

| Phase 4 Mechanism / Capability | Status | Offline / Host / Fixture Evidence | Remaining Target Device Gap |
|---|---|---|---|
| `IRB1WireCodec` (24-byte Big-Endian Framing + `irb_unrotate`) | `HOST_TESTED` | Byte-for-byte parity with `iOSRemoteBridge/shared/irb_protocol.h` + `codex/device-observation` `flagBinaryJPEG (2)`; rejects bad magic/version/reserved/flags/oversized payloads; rejects network `IRB_HID (131)`; verifies `0/90/180/270` unrotation & rejects continuous H.264 default (`Phase4VisualAndOpenCodeTests`) | Verify live Wi-Fi TLS pinned pairing and on-demand JPEG capture latency against `iosremotebridged` on vPhone iOS 26.6.2 |
| `VisualObservationGuard` (Spec §18.2–§18.4 Safety Guard) | `HOST_TESTED` | Enforces single exclusive input lease, explicit scope confirmation, `PolicyEngine` `DataCategory.screenshots` outbound consent, foreground bundle verification, `stale_observation` rejection, mandatory post-action re-observation, `insert_text` checks (`literal_text_ready`, non-secure field, editable focus, `<=1024` UTF-16, zero Return/auto-submit), 10-action/120s budget pauses, user takeover pause, lock-screen immediate halt, disconnect non-replay, and `submitted`/`completed`/`accepted` != verified (`Phase4VisualAndOpenCodeTests`) | Verify live `IOHIDUnicode`/`UTF16LE` input readiness, real lock-screen status hook, and live post-action screenshot verification on vPhone |
| `OpenCodeSupervisor` (On-Demand Headless, Zero Idle Residency) | `HOST_TESTED` / `FIXTURE_TESTED` | Invokes `opencode run --standalone --format json` via `POSIXSubprocessRunner` (zero shell), isolates per-task `0700` workspace (`HOME`/`TMPDIR` confined, restricted `opencode.json`), strips all host secrets (`FLASH_API_KEY`, `DOTS_BRIDGE_API_KEY`, `IRB_PAIRING_SECRET`, `OPENCODE_SERVER_PASSWORD`, `SSH_AUTH_SOCK`), enforces concurrency=1, tolerates malformed JSONL, cleans workspace, guarantees `activeProcessCount == 0` at idle (`Phase4VisualAndOpenCodeTests`) | Measure real OpenCode 2.6.7-2 + Node.js 26.13.0-2 cold start, peak RSS, and memory reclamation on vPhone iOS 26.6.2 |
| `RestrictedMCPProxy` (Spec §6.3, §11.3 Tool Gateway) | `HOST_TESTED` | Hard-blocks `bash`, `shell`, `exec`, `irb.credentials`, `irb.raw_hid`, `keychain.read`, `files.write`, `opencode.server` (`mcp_tool_forbidden`); routes safe P0 `device.info` through `PolicyEngine` -> `ExecutionBrokerEngine`; pauses P1/P2 writes (`reminders.create`, `settings.set`) with persisted `ApprovalRequestRecord` requiring user confirmation (`Phase4VisualAndOpenCodeTests`) | Verify end-to-end live MCP stdio/socket transport wiring with OpenCode 2.6.7-2 binary on vPhone |
| Indirect Prompt Injection & Codex Isolation Matrix | `HOST_TESTED` | Tested 9 adversarial injection vectors (calendar notes, emails, OCR screenshots, web excerpts, Dot replies, OpenCode proposals) + forged P0 risk escalation + `preferCodex` rejection: **0 unauthorized local side effects**, `openCodeRunningProcesses == 0`, `codexRunningProcesses == 0` (`Phase3Phase4AdversarialTests`) | Re-run adversarial battery with live vision/Flash models on vPhone; Codex automated execution remains HARD-DISABLED until Spec §11.5 jailbreak isolation proof |

## 3. Full Automated Verification & Host Benchmark Summary (2026-12-29, Linux x86_64)

- **Swift 6 Build (`swift build`)**: **0 errors, 0 warnings**
- **Swift 6 Full Test Suite (`swift test`)**: **61 / 61 passed, 0 failures** (`16.728s` total)
  - `PersonalAgentUnitTests`: `UnitTests` (7) + `Phase2UnitTests` (3) + `MarkdownDocumentTests` (21) + `Phase4VisualAndOpenCodeTests` (3) = **34 tests**
  - `PersonalAgentIntegrationTests`: `IntegrationTests` (2) + `Phase2WorkflowAndMultiProcessTests` (4) + `Phase3DotGatewayTests` (4) = **10 tests**
  - `PersonalAgentSecurityTests`: `SecurityTests` (5) + `Phase2SecurityTests` (2) + `Phase3Phase4AdversarialTests` (1) = **8 tests**
  - `PersonalAgentSemanticsTests`: `SemanticsTests` (2 tests covering 540+ Chinese safety utterances) = **2 tests**
  - `PersonalAgentRecoveryTests`: `RecoveryTests` (3) + `Phase2RecoveryAndPreAuthTests` (2) = **5 tests**
  - `PersonalAgentDeviceFixtureTests`: `DeviceFixtureTests` (2) = **2 tests**
- **Python Packaging Verification (`Tests/Fixtures/test_packaging.py`)**: **3 / 3 passed** (`0.082s`)
- **Host-Only Cold Startup + WAL + Authenticated IPC Benchmark (`Benchmarks/benchmark_harness.py`, n=20, Linux x86_64)**:
  - `P50 = 45.11 ms`, `P90 = 59.31 ms`, `P95 = 60.84 ms`, `Max = 111.49 ms`, `error_rate = 0.0`
- **Host-Only Warm Local Query Baseline (`testHostLocalLatencyBaseline`, n=50, Linux x86_64)**:
  - `T1_persist_P50 = 1.66 ms`, `T10_total_P95 = 94.12 ms`
- **Host-Only `agentd --probe` Snapshot**:
  - `schema = personal-agent-ios.phase0-probe.v1`, `capabilities = 37`, `sqliteJournalMode = wal`, `RSS = 31.26 MB (32,780,288 bytes)`, `openCodeRunningProcesses = 0`, `codexRunningProcesses = 0`
