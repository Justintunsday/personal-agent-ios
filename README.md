# Personal Agent for iOS (`personal-agent-ios`)

> **Status**: Phase 0, Phase 1 & Phase 2 Core Engine, L2 Multi-Step Workflow Engine, Cross-Process `agentd -> agent-execd` IPC, Bounded Pre-Authorization Runner, `Unknown` Read-Only Reconciler, SwiftUI Client, RootHide/Rootless Packaging & 56 Automated Tests Implemented (`HOST_TESTED` / `FIXTURE_TESTED`; target vPhone iOS 26.6.2 `VPHONE_VERIFIED` pending live device run).
>
> **Primary Target**: RootHide / iOS 26.6.2 (Build `23G90` to be verified at runtime) / vPhone / `iphoneos-arm64e`
> **Secondary Compatibility**: Dopamine Rootless / iOS 16.1.1 (`20B101`) / `iphoneos-arm64`

A unified, native-first, locally controlled Personal AI Agent for jailbroken iPhone:
- **One User Entry**: Native SwiftUI client with iOS 26 Liquid Glass (`PersonalAgent.app`) and zero-dependency CommonMark/GFM `PersonalAgentMarkdown`.
- **One Unified Conversation & State Store**: Non-root Swift `agentd` owning SQLite WAL + FTS5 (schema v2: conversations, messages, tasks, task steps, receipts, approvals, memories, object references, pre-auth snapshots, inbox/outbox, telemetry).
- **One Authoritative Permission & Privacy Policy**: `P0`/`P1`/`P2`/`P3` risk gating, local outbound privacy scanning, explicit provider consent, bounded P1 pre-authorizations (`PreAuthorizationRuleRunner`), and cross-process HMAC single-use execution permits.
- **One Unique Reply Coordinator**: Transactional `final_responses` UNIQUE enforcement + `clientMessageID` deduplication + Spec §15.2 `UnknownReconciler` (read-only reconciliation, zero blind retries).
- **On-Demand Restricted Execution**: Non-root `agent-execd` tool broker powered by `POSIXSubprocessRunner` (`posix_spawn`, sanitized env, zero shell), strict allowlist, bounded authorized-root file access, and independent readback verification. Heavy executors (`OpenCode`, `Codex`, `Dot`, `iOSRemoteBridge`) stay at **0 idle processes** during ordinary chat, lightweight actions, and L2 workflows.

## Project Structure

- `Contracts/`: Versioned models, 10-state `VerificationStatus`, 8-flag `CapabilityFlags`, `TaskState` machine, `ControlAPIResult` (`ios-control-bridge.result.v1`), `StructuredDecision`, `SingleUsePermit`, `ConversationObjectReference`, and all 16+2 local IPC contracts (`ReconcileTask`, `CreatePreAuthorization`).
- `Platform/`: Dynamic RootHide/Rootless `BootstrapResolver` (`libroot`, `.jbroot` symlink, `.jbroot-<hex>`, path/symlink escape guard), `DeviceIdentityProvider`, `RuntimeHealthChecker`, `RootHideEnvironmentTracker`, and 37-entry fine-grained `CapabilityRegistry`.
- `Adapters/`: Direct low-latency `FlashDirectHTTPClient` (HTTPS JSON/SSE, server-side thinking control, pure-chat stream gating, no-redirect), `POSIXSubprocessRunner` (`posix_spawn` cross-platform runner), `ControlAPIAdapter`, `AppleFrameworksAdapter` (`device.info`, EventKit calendar/reminders read+write, separate AlarmKit boundary), and Phase 3–5 isolated boundaries (`Dot`, `OpenCode`, `Codex`, `RemoteBridge`, `LocalModel`).
- `AgentCore/`: `SQLiteStore` (WAL + FTS5 + schema v2), `PolicyEngine`, `PreAuthorizationRuleRunner`, `SemanticSafetyGuard`, `ContextBuilder`, `ObjectReferenceStore`, `ConversationSummarizer`, `TaskScheduler`, `UnknownReconciler`, `ReplyCoordinator`, `MemoryService`, `WorkflowEngine`, `ExecutionBrokerEngine`, and `AgentOrchestrator`.
- `Services/`: Authenticated `IPC` (`UnixDomainSocketIPCServer/Client`, `RemoteIPCExecutionBroker`, `IPCAuthenticator`, `XPCTransport`), `AgentDaemon` (`agentd`), `ExecutionBroker` (`agent-execd`), and `NotificationService`.
- `App/`: Native SwiftUI iOS 26 Liquid Glass client adapted from BridgeChat v0.5.0 & `dots-bridge-client`, plus cross-platform `App/MarkdownCore` (`PersonalAgentMarkdown` library).
- `Packaging/`: Compiled C Mach-O non-root launchers + Theos `Makefile`, non-root `mobile` LaunchDaemon plists, minimal RootHide entitlements (`container-required = false`), deterministic RootHide/Rootless `.deb` builder (`package_deb.py`) & verifier (`verify_package.py`).
- `Tests/`: 6 Swift test targets (**53 tests**) + Python packaging suite (**3 tests**).
- `Documentation/` & `Evidence/`: [REPO_ANALYSIS.md](Documentation/REPO_ANALYSIS.md), [BUILD_AND_DEPLOY.md](Documentation/BUILD_AND_DEPLOY.md), [PHASE0_PHASE1_GAP_MATRIX.md](Evidence/PHASE0_PHASE1_GAP_MATRIX.md), [PHASE2_VERIFICATION_MATRIX.md](Evidence/PHASE2_VERIFICATION_MATRIX.md), and `device-verification-template.json`.

## Quick Verification

```bash
swift build
swift test --verbose
python3 Packaging/RootHide/package_deb.py --scheme both --output-dir build/packages
python3 Packaging/RootHide/verify_package.py build/packages/*.deb
```
