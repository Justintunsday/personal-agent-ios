# Personal Agent for iOS (`personal-agent-ios`)

> **Status**: Phase 0–4 Core Engine Implemented & Verified Offline — Core Conversation/Permission/IPC/Packaging (Phase 0–1), L2 Deterministic Workflow + Multi-Process `agent-execd` + `UnknownReconciler` + Bounded `PreAuthorizationRuleRunner` (Phase 2), Reliable Async Dot Gateway (`DotsBridgeHTTPClient` + `DotSyncCoordinator`, Phase 3), `iOSRemoteBridge` `IRB1` Codec + `VisualObservationGuard` + Headless `OpenCodeSupervisor` + `RestrictedMCPProxy` (Phase 4), and **64 Automated Tests** (**61 Swift + 3 Python Packaging**, 0 failures; `HOST_TESTED` / `FIXTURE_TESTED`; target vPhone iOS 26.6.2 `VPHONE_VERIFIED` pending live device run).
>
> **Primary Target**: RootHide / iOS 26.6.2 (Build `23G90` to be verified at runtime) / vPhone / `iphoneos-arm64e`
> **Secondary Compatibility**: Dopamine Rootless / iOS 16.1.1 (`20B101`) / `iphoneos-arm64`

A unified, native-first, locally controlled Personal AI Agent for jailbroken iPhone:
- **One User Entry**: Native SwiftUI client with iOS 26 Liquid Glass (`PersonalAgent.app`) and zero-dependency CommonMark/GFM `PersonalAgentMarkdown`.
- **One Unified Conversation & State Store**: Non-root Swift `agentd` owning SQLite WAL + FTS5 (schema v3: conversations, messages, tasks, task steps, receipts, approvals, memories, object references, pre-auth snapshots, inbox/outbox, external runs, Dot consumer cursors, telemetry).
- **One Authoritative Permission & Privacy Policy**: `P0`/`P1`/`P2`/`P3` risk gating, local outbound privacy scanning, explicit provider consent (including `DataCategory.screenshots`), bounded P1 pre-authorizations (`PreAuthorizationRuleRunner`), and cross-process HMAC single-use execution permits.
- **One Unique Reply Coordinator**: Transactional `final_responses` UNIQUE enforcement + `clientMessageID` deduplication + Spec §15.2 `UnknownReconciler` + Phase 3 Outbox/Inbox reliable async Dot delivery (`delivery_status != reply_status`, ACK-after-commit, late-reply-after-cancel protection).
- **On-Demand Restricted Execution & Visual Guard**: Non-root `agent-execd` tool broker (`POSIXSubprocessRunner`, sanitized env, zero shell), `VisualObservationGuard` (single input lease, `stale_observation`, disconnect non-replay, `insert_text` 1024 UTF-16 limit, post-action re-observation), `OpenCodeSupervisor` (concurrency=1, `0700` isolated workspace, **0 idle processes**), and `RestrictedMCPProxy`. Heavy executors (`OpenCode`, `Codex`, `Dot`, `iOSRemoteBridge`) stay at **0 idle processes**; Codex automated execution remains hard-disabled pending Spec §11.5 isolation proof.

## Project Structure

- `Contracts/`: Versioned models, 10-state `VerificationStatus`, 8-flag `CapabilityFlags`, `TaskState` machine, `ControlAPIResult` (`ios-control-bridge.result.v1`), `StructuredDecision`, `SingleUsePermit`, `DotContracts`, `Phase4Contracts`, and all 16+2 local IPC contracts.
- `Platform/`: Dynamic RootHide/Rootless `BootstrapResolver` (`libroot`, `.jbroot` symlink, `.jbroot-<hex>`, path/symlink escape guard), `DeviceIdentityProvider`, `RuntimeHealthChecker`, `RootHideEnvironmentTracker`, and 37-entry fine-grained `CapabilityRegistry`.
- `Adapters/`: Direct low-latency `FlashDirectHTTPClient` (HTTPS JSON/SSE, server-side thinking control, pure-chat stream gating, no-redirect), `DotsBridgeHTTPClient` (all 8 Spec §20.1 routes), `IRB1WireCodec` (24-byte big-endian wire codec + `irb_unrotate`), `OpenCodeSupervisor` (on-demand headless runner), `POSIXSubprocessRunner`, `ControlAPIAdapter`, `AppleFrameworksAdapter`, and Codex/LocalModel boundaries.
- `AgentCore/`: `SQLiteStore` (WAL + FTS5 + schema v3), `PolicyEngine`, `PreAuthorizationRuleRunner`, `SemanticSafetyGuard`, `ContextBuilder`, `ObjectReferenceStore`, `ConversationSummarizer`, `TaskScheduler`, `UnknownReconciler`, `ReplyCoordinator`, `MemoryService`, `WorkflowEngine`, `DotSyncCoordinator`, `VisualObservationGuard`, `RestrictedMCPProxy`, `ExecutionBrokerEngine`, and `AgentOrchestrator`.
- `Services/`: Authenticated `IPC` (`UnixDomainSocketIPCServer/Client`, `RemoteIPCExecutionBroker`, `IPCAuthenticator`, `XPCTransport`), `AgentDaemon` (`agentd`), `ExecutionBroker` (`agent-execd`), and `NotificationService`.
- `App/`: Native SwiftUI iOS 26 Liquid Glass client adapted from BridgeChat v0.5.0 & `dots-bridge-client`, plus cross-platform `App/MarkdownCore` (`PersonalAgentMarkdown` library).
- `Packaging/`: Compiled C Mach-O non-root launchers + Theos `Makefile`, non-root `mobile` LaunchDaemon plists, minimal RootHide entitlements (`container-required = false`), deterministic RootHide/Rootless `.deb` builder (`package_deb.py`) & verifier (`verify_package.py`).
- `Tests/`: 6 Swift test targets (**61 tests**) + Python packaging suite (**3 tests**).
- `Documentation/` & `Evidence/`: [REPO_ANALYSIS.md](Documentation/REPO_ANALYSIS.md), [BUILD_AND_DEPLOY.md](Documentation/BUILD_AND_DEPLOY.md), [PHASE0_PHASE1_GAP_MATRIX.md](Evidence/PHASE0_PHASE1_GAP_MATRIX.md), [PHASE2_VERIFICATION_MATRIX.md](Evidence/PHASE2_VERIFICATION_MATRIX.md), [PHASE3_PHASE4_VERIFICATION_MATRIX.md](Evidence/PHASE3_PHASE4_VERIFICATION_MATRIX.md), and `device-verification-template.json`.

## Quick Verification

```bash
swift build
swift test --verbose
python3 Packaging/RootHide/package_deb.py --scheme both --output-dir build/packages
python3 Packaging/RootHide/verify_package.py build/packages/*.deb
```
