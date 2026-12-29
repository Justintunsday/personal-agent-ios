# Personal Agent for iOS (`personal-agent-ios`)

> **Status**: Phase 0–6 Offline Engineering Complete & Dual-Platform CI Verified — Core Engine/Packaging (Phase 0–1), L2 Multi-Step Workflow + Multi-Process `agent-execd` + `UnknownReconciler` + Bounded `PreAuthorizationRuleRunner` (Phase 2), Reliable Async Dot Gateway (Phase 3), `IRB1WireCodec` + `VisualObservationGuard` + Headless `OpenCodeSupervisor` + `RestrictedMCPProxy` (Phase 4), `CodexExecutionGateway` (§11.5 isolation gate + task bundle fallback) + `SystemEntryGateway` (Siri/Intents/Widget/Live Activity via `agentd`) + `LocalModelRuntimeGateway` (Phase 5), Accelerated 200-Cycle Endurance/Reliability/Visual-Edge/Privacy Audit + Turnkey One-Shot vPhone Evidence Collector (Phase 6 prep), and **77 Automated Tests** (**71 Swift + 6 Python Packaging/Privacy/Tooling**, 0 failures; `HOST_TESTED` / `FIXTURE_TESTED`; `macos-26` + `Xcode 26.2` iOS 26 Liquid Glass App & RootHide/Rootless `.deb` `BUILD_PASSED`; live vPhone iOS 26.6.2 `VPHONE_VERIFIED` pending single-session device verification).
>
> **Primary Target**: RootHide / iOS 26.6.2 (Build `23G90` to be verified at runtime) / vPhone / `iphoneos-arm64e`
> **Secondary Compatibility**: Dopamine Rootless / iOS 16.1.1 (`20B101`) / `iphoneos-arm64`

A unified, native-first, locally controlled Personal AI Agent for jailbroken iPhone:
- **One User Entry**: Native SwiftUI client with iOS 26 Liquid Glass (`PersonalAgent.app`), zero-dependency CommonMark/GFM `PersonalAgentMarkdown`, and unified `SystemEntryGateway` routing Siri Native Bridge / App Intents / Shortcuts / Widget / Live Activity strictly through `agentd` (never directly to a root OpenCode backend).
- **One Unified Conversation & State Store**: Non-root Swift `agentd` owning SQLite WAL + FTS5 (schema v3: conversations, messages, tasks, task steps, receipts, approvals, memories, object references, pre-auth snapshots, inbox/outbox, external runs, Dot consumer cursors, telemetry).
- **One Authoritative Permission & Privacy Policy**: `P0`/`P1`/`P2`/`P3` risk gating, local outbound privacy scanning, explicit provider consent (including `DataCategory.screenshots`), bounded P1 pre-authorizations (`PreAuthorizationRuleRunner`), lock-screen write blocking & privacy redaction, and cross-process HMAC single-use execution permits.
- **One Unique Reply Coordinator**: Transactional `final_responses` UNIQUE enforcement + `clientMessageID` deduplication + Spec §15.2 `UnknownReconciler` + Phase 3 Outbox/Inbox reliable async Dot delivery (`delivery_status != reply_status`, ACK-after-commit, late-reply-after-cancel protection).
- **On-Demand Restricted Execution, Visual Guard & Codex Isolation**: Non-root `agent-execd` tool broker (`POSIXSubprocessRunner`, sanitized env, zero shell), `VisualObservationGuard` (single input lease, `stale_observation`, disconnect non-replay, `insert_text` 1024 UTF-16 limit, post-action re-observation), `OpenCodeSupervisor` (concurrency=1, `0700` isolated workspace, **0 idle processes**), `RestrictedMCPProxy`, `CodexExecutionGateway` (Mach-O entitlement byte scanner + Spec §11.5 reviewable task bundle fallback + **0 idle processes**), and `LocalModelRuntimeGateway` (honest offline capability reporting).

## Project Structure

- `Contracts/`: Versioned models, 10-state `VerificationStatus`, 8-flag `CapabilityFlags`, `TaskState` machine, `ControlAPIResult` (`ios-control-bridge.result.v1`), `StructuredDecision`, `SingleUsePermit`, `DotContracts`, `Phase4Contracts`, `Phase5Contracts`, and all 16+2 local IPC contracts.
- `Platform/`: Dynamic RootHide/Rootless `BootstrapResolver` (`libroot`, `.jbroot` symlink, `.jbroot-<hex>`, path/symlink escape guard), `DeviceIdentityProvider`, `RuntimeHealthChecker`, `RootHideEnvironmentTracker`, and 37-entry fine-grained `CapabilityRegistry`.
- `Adapters/`: Direct low-latency `FlashDirectHTTPClient`, `DotsBridgeHTTPClient` (all 8 Spec §20.1 routes), `IRB1WireCodec` (24-byte big-endian wire codec + `irb_unrotate`), `OpenCodeSupervisor`, `CodexExecutionGateway` (`CodexEntitlementAuditor` + `CodexWireProtocol`), `POSIXSubprocessRunner`, `ControlAPIAdapter`, and `AppleFrameworksAdapter`.
- `AgentCore/`: `SQLiteStore` (WAL + FTS5 + schema v3), `PolicyEngine`, `PreAuthorizationRuleRunner`, `SemanticSafetyGuard`, `ContextBuilder`, `ObjectReferenceStore`, `ConversationSummarizer`, `TaskScheduler`, `UnknownReconciler`, `ReplyCoordinator`, `MemoryService`, `WorkflowEngine`, `DotSyncCoordinator`, `VisualObservationGuard`, `RestrictedMCPProxy`, `SystemEntryGateway`, `LocalModelRuntimeGateway`, `ExecutionBrokerEngine`, and `AgentOrchestrator`.
- `Services/`: Authenticated `IPC` (`UnixDomainSocketIPCServer/Client`, `RemoteIPCExecutionBroker`, `IPCAuthenticator`, `XPCTransport`), `AgentDaemon` (`agentd`), `ExecutionBroker` (`agent-execd`), and `NotificationService`.
- `App/`: Native SwiftUI iOS 26 Liquid Glass client adapted from BridgeChat v0.5.0 & `dots-bridge-client`, plus cross-platform `App/MarkdownCore` (`PersonalAgentMarkdown` library).
- `Packaging/` & `scripts/`: Compiled C Mach-O non-root launchers + Theos `Makefile`, non-root `mobile` LaunchDaemon plists, minimal RootHide entitlements (`container-required = false`), deterministic `.deb` builder/verifier, `build_ios_app.py` (Xcode 26 Liquid Glass), `privacy_and_repo_audit.py` (Spec §27.5), and `vphone_one_shot_verify.py` (turnkey Spec §28/§32 device acceptance).
- `Tests/`: 6 Swift test targets (**71 tests**) + Python packaging/privacy/tooling suite (**6 tests**).
- `Documentation/` & `Evidence/`: [REPO_ANALYSIS.md](Documentation/REPO_ANALYSIS.md), [BUILD_AND_DEPLOY.md](Documentation/BUILD_AND_DEPLOY.md), [PHASE0_PHASE1_GAP_MATRIX.md](Evidence/PHASE0_PHASE1_GAP_MATRIX.md), [PHASE2_VERIFICATION_MATRIX.md](Evidence/PHASE2_VERIFICATION_MATRIX.md), [PHASE3_PHASE4_VERIFICATION_MATRIX.md](Evidence/PHASE3_PHASE4_VERIFICATION_MATRIX.md), [PHASE5_VERIFICATION_MATRIX.md](Evidence/PHASE5_VERIFICATION_MATRIX.md), [PHASE6_OFFLINE_STABILITY_AND_RUNBOOK.md](Evidence/PHASE6_OFFLINE_STABILITY_AND_RUNBOOK.md), and `device-verification-template.json`.

## Quick Verification

```bash
swift build
swift test --verbose
python3 scripts/privacy_and_repo_audit.py
python3 -m unittest discover -s Tests/Fixtures -v
python3 Packaging/RootHide/package_deb.py --scheme both --output-dir build/packages
python3 Packaging/RootHide/verify_package.py build/packages/*.deb
```
