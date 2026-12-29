# Phase 2 Verification Matrix & Honest Device Gap Report

> **Honesty Rule (Spec §0.3 #5, #6, #17 & §28)**:
> All checks below were executed on an Ubuntu 24.04 Linux x86_64 host (`Swift 6.0.3`, SQLite WAL + FTS5) with real multi-process Unix Domain Sockets and isolated fixture `iosctl` scripts.
> Every item is strictly tagged with its true verification level (`IMPLEMENTED`, `BUILD_PASSED`, `HOST_TESTED`, `FIXTURE_TESTED`). **Zero items are claimed as `VPHONE_VERIFIED` or `DEVICE_VERIFIED`.**

## 1. Phase 2 Capabilities & Architectural Mechanisms

| Phase 2 Mechanism / Capability | Status | Offline / Host Evidence | Remaining Target Device Gap (vPhone iOS 26.6.2 / Physical iPhone) |
|---|---|---|---|
| Cross-Platform `POSIXSubprocessRunner` (`posix_spawn`) | `HOST_TESTED` | Fixed `argv` (zero shell metacharacter execution), env sanitization (strips `EVIL_SECRET`, `LD_PRELOAD`, `DYLD_INSERT_LIBRARIES`), 512 KiB cap truncation, `SIGTERM -> SIGKILL` timeout (`Phase2UnitTests`) | Verify `posix_spawn` under iOS 26 RootHide `mobile` (UID 501) sandbox/entitlements |
| Real Multi-Process `agentd -> agent-execd` IPC (`RemoteIPCExecutionBroker`) | `HOST_TESTED` / `FIXTURE_TESTED` | Spawned real `.build/debug/agent-execd` child process, authenticated over `AF_UNIX` + `SO_PEERCRED` + HMAC challenge-response, passed cross-process `device.info`, rejected single-use permit replay, executed fixture `settings.set` (`Phase2WorkflowAndMultiProcessTests`) | Verify `launchd` on-demand socket activation & `getpeereid`/`LOCAL_PEERPID` between two `mobile` processes on RootHide vPhone |
| Cross-Process `SingleUsePermit` HMAC Round-Trip | `HOST_TESTED` | Caught & fixed sub-second ISO-8601 timestamp mismatch across OS process boundaries; whole-second epoch payload verified end-to-end across live `agentd -> agent-execd` | Verify `permit.secret` file permissions (`0600`) & Keychain/container sharing on RootHide |
| L2 Deterministic Multi-Step `WorkflowEngine` | `FIXTURE_TESTED` | Parallel P0 read (`calendar.events` + `weather.forecast`, max 3 concurrent), persisted `task_steps`, P2 `reminders.create` approval pause & readback, partial failure resilience (weather failure preserves calendar and marks `Partial`), rejection preserves verified read results (`Phase2WorkflowAndMultiProcessTests`) | Re-verify end-to-end with live EventKit + Open-Meteo/WeatherKit + DeepSeek Flash on vPhone |
| Spec §10.3 Outbound Privacy Fallback in Multi-Step Workflows | `FIXTURE_TESTED` | When `ProviderDataAuthorization` omits `.privateCalendar`, `WorkflowEngine` keeps calendar contents strictly on-device (`flash.callCount == 1`, zero cloud leaks) and composes deterministic local departure advice | Verify live cloud traffic capture on vPhone confirms zero unconsented PII egress |
| P2 Sensitive Writes (`reminders.*`, `calendar.event_*`, `alarms.*`) | `HOST_TESTED` / `IMPLEMENTED` | PolicyEngine classifies all as `P2`, rejects pre-authorization creation (`createPreAuthorization`), enforces strict schemas & IDs, dispatches EventKit (`AppleFrameworksAdapter`) or `ControlAPIAdapter` by single selected backend (`Phase2SecurityTests`) | Verify EventKit TCC read/write prompts, ReminderKit fallback, and iOS 26 AlarmKit vs MobileTimer behavior on vPhone |
| Authorized-Root Read-Only File Access (`files.list`, `files.read`) | `HOST_TESTED` | Blocks out-of-root paths, `..` traversal, and symlink escapes at BOTH `PolicyEngine` AND `ExecutionBrokerEngine` layers; excludes escaping symlinks from listing; caps bytes (64 KiB) & redacts embedded secrets (`Phase2SecurityTests`) | Verify iOS sandbox/container & user-selected folder bookmark permissions on vPhone |
| Spec §15.2 `UnknownReconciler` (Read-Only Reconciliation) | `FIXTURE_TESTED` | All 3 outcomes verified with 0 blind write retries: (A) probe confirms applied -> `Verifying -> Succeeded`; (B) probe shows unchanged -> `Unknown -> AwaitingApproval` with fresh confirmation card; (C) probe unavailable -> stays `Unknown` (`Phase2RecoveryAndPreAuthTests`) | Verify recovery across real vPhone daemon kill, respring, and snapshot rollback |
| Spec §17.6 Bounded Pre-Auth Rule Runner (`PreAuthorizationRuleRunner`) | `FIXTURE_TESTED` | Verified exact weekday 22:00 `volume <= 25%` 11-step flow: weekend skip, out-of-hour skip, lock-screen block, already-within-cap skip, execution + readback + SQLite v2 snapshot persistence across simulated restart, daily cap dedup, failure halt with 0 retry loops, AND user-override restore protection (`Phase2RecoveryAndPreAuthTests`) | Verify real iOS 26 lock-screen notification feed (`SBLockScreenManager`/`notifyd`) and native volume helper on vPhone/physical iPhone |
| Working Memory `ObjectReferenceStore` + `ConversationSummarizer` | `HOST_TESTED` | SQLite v2 migration (`conversation_object_refs`, `preauth_snapshots`), entity ID extraction across restarts, concise context injection, deterministic older-turn compression with secret redaction, and synchronous summary wipe on `deleteMemory` (`Phase2UnitTests`) | Verify multi-turn Chinese coreference resolution accuracy against live DeepSeek Flash |
| BridgeChat `MarkdownDocument` AST (`PersonalAgentMarkdown`) | `HOST_TESTED` (portable Linux parser) | All 21 CommonMark/GFM cases passed (headings, fenced code, quotes, ordered/unordered/task lists, GFM table alignments & ragged padding, thematic breaks, balanced-paren URLs, `javascript:`/`file:`/`tel:` stripping, image fallback, 24-level depth cap) (`MarkdownDocumentTests`) | Run `MarkdownDocumentTests` on macOS/iOS CI (`macos-26`) to verify Apple Foundation `AttributedString(markdown:)` + `PresentationIntent` path |
| SwiftUI App Phase 2 Views (`TasksView`, `AutomationsView`, `AgentAppStore`) | `IMPLEMENTED` | Multi-step `TaskStepRecord` progress UI, `Unknown` "只读核对" action button, bounded P1 pre-authorization listing/creation/revocation | Compile via `.github/workflows/build-ios26-app.yml` (`macos-26` + `Xcode_26.2.app`) and visually verify on vPhone iOS 26.6.2 |
| RootHide & Rootless `.deb` Packaging (`0.2.0-phase2`) | `HOST_TESTED` | Deterministic `iphoneos-arm64e` & `iphoneos-arm64` `.deb` built & statically verified (`verify_package.py`: 2 non-root LaunchDaemons, zero `var/jb` leakage in `arm64e`, zero Node/OpenCode/Codex deps); `clang -Wall -Wextra -Werror` clean on C launcher | Cross-compile `arm64-apple-ios` binaries on `macos-26` and install via `dpkg -i` on vPhone |

## 2. Automated Test & Host Benchmark Summary (2026-12-29, Linux x86_64)

- **Swift 6 Test Suite (`swift test`)**: **53 / 53 passed, 0 failures** (`13.212s` total)
  - `UnitTests` (7) + `Phase2UnitTests` (3) + `MarkdownDocumentTests` (21) = 31 tests
  - `IntegrationTests` (2) + `Phase2WorkflowAndMultiProcessTests` (4) = 6 tests
  - `SecurityTests` (5) + `Phase2SecurityTests` (2) = 7 tests
  - `SemanticsTests` (2 tests covering 540+ Chinese safety utterances) = 2 tests
  - `RecoveryTests` (3) + `Phase2RecoveryAndPreAuthTests` (2) = 5 tests
  - `DeviceFixtureTests` (2) = 2 tests
- **Python Packaging Verification (`Tests/Fixtures/test_packaging.py`)**: **3 / 3 passed** (`0.071s`)
- **Host-Only Cold Startup + WAL + Authenticated IPC Benchmark (`Benchmarks/benchmark_harness.py`, n=20, Linux x86_64)**:
  - `P50 = 37.04 ms`, `P90 = 40.43 ms`, `P95 = 56.62 ms`, `Max = 101.26 ms`, `error_rate = 0.0`
- **Host-Only Warm Local Query Baseline (`testHostLocalLatencyBaseline`, n=50, Linux x86_64)**:
  - `T1_persist_P50 = 1.57 ms`, `T10_total_P95 = 93.69 ms`
- **Host-Only `agentd --probe` Snapshot**:
  - `schema = personal-agent-ios.phase0-probe.v1`, `capabilities = 37`, `sqliteJournalMode = wal`, `RSS = 28.89 MB`, `openCodeRunningProcesses = 0`, `codexRunningProcesses = 0`
