# Personal Agent for iOS (`personal-agent-ios`)

> **Status**: Phase 0 & Phase 1 Engineering Core, SwiftUI Client, RootHide/Rootless Packaging & Automated Test Suites Implemented (`HOST_TESTED` / `FIXTURE_TESTED`; target vPhone iOS 26.6.2 `VPHONE_VERIFIED` pending live device run).
>
> **Primary Target**: RootHide / iOS 26.6.2 (Build `23G90` to be verified at runtime) / vPhone / `iphoneos-arm64e`
> **Secondary Compatibility**: Dopamine Rootless / iOS 16.1.1 (`20B101`) / `iphoneos-arm64`

A unified, native-first, locally controlled Personal AI Agent for jailbroken iPhone:
- **One User Entry**: Native SwiftUI client with iOS 26 Liquid Glass (`PersonalAgent.app`).
- **One Unified Conversation & State Store**: Non-root Swift `agentd` owning SQLite WAL + FTS5.
- **One Authoritative Permission & Privacy Policy**: `P0`/`P1`/`P2`/`P3` risk gating, local outbound privacy scanning, explicit provider consent, bounded pre-authorizations, and HMAC single-use execution permits.
- **One Unique Reply Coordinator**: Transactional `final_responses` UNIQUE enforcement + `clientMessageID` deduplication.
- **On-Demand Restricted Execution**: Non-root `agent-execd` tool broker with strict allowlist, structured parameter validation, and readback verification. Heavy executors (`OpenCode`, `Codex`, `Dot`, `iOSRemoteBridge`) stay at **0 idle processes** during ordinary chat and lightweight device operations.

## Project Structure

- `Contracts/`: Versioned models, 10-state `VerificationStatus`, 8-flag `CapabilityFlags`, `TaskState` machine, `ControlAPIResult` (`ios-control-bridge.result.v1`), `StructuredDecision`, `SingleUsePermit`, and all 16 local IPC contracts.
- `Platform/`: Dynamic RootHide/Rootless `BootstrapResolver` (`libroot`, `.jbroot` symlink, `.jbroot-<hex>`, path/symlink escape guard), `DeviceIdentityProvider`, `RuntimeHealthChecker`, `RootHideEnvironmentTracker`, and fine-grained `CapabilityRegistry`.
- `Adapters/`: Direct low-latency `FlashDirectHTTPClient` (HTTPS JSON/SSE, server-side thinking control, pure-chat stream gating, no-redirect), `ControlAPIAdapter` (fixed argv `iosctl`, exit-code & readback tolerance validation), `AppleFrameworksAdapter` (`device.info`, EventKit, separate AlarmKit boundary), and Phase 2–5 isolated boundaries (`Dot`, `OpenCode`, `Codex`, `RemoteBridge`, `LocalModel`).
- `AgentCore/`: `SQLiteStore` (WAL + FTS5 + all 16 entities), `PolicyEngine`, `SemanticSafetyGuard`, `ContextBuilder`, `TaskScheduler`, `ReplyCoordinator`, `MemoryService`, `ExecutionBrokerEngine`, and `AgentOrchestrator`.
- `Services/`: Authenticated `IPC` (`UnixDomainSocketIPCServer/Client`, `IPCAuthenticator`, `XPCTransport`), `AgentDaemon` (`agentd`), `ExecutionBroker` (`agent-execd`), and `NotificationService`.
- `App/`: Native SwiftUI iOS 26 Liquid Glass client adapted from BridgeChat v0.5.0 & `dots-bridge-client` (Chat, Conversations, Composer, Markdown, Tasks, Memory, Permissions, Automations, Settings/Models/Device, Diagnostics).
- `Packaging/`: Compiled C Mach-O non-root launchers + Theos `Makefile`, non-root `mobile` LaunchDaemon plists, minimal RootHide entitlements (`container-required = false`), deterministic RootHide/Rootless `.deb` builder (`package_deb.py`) & verifier (`verify_package.py`).
- `Tests/`: 6 automated test suites (`Unit`, `Integration`, `Security`, `Semantics`, `Recovery`, `Device`).
- `Documentation/` & `Evidence/`: [REPO_ANALYSIS.md](Documentation/REPO_ANALYSIS.md), [BUILD_AND_DEPLOY.md](Documentation/BUILD_AND_DEPLOY.md), [PHASE0_PHASE1_GAP_MATRIX.md](Evidence/PHASE0_PHASE1_GAP_MATRIX.md), and `device-verification-template.json`.

## Quick Verification

```bash
swift build
swift test --verbose
python3 Packaging/RootHide/package_deb.py --scheme both --output-dir build/packages
python3 Packaging/RootHide/verify_package.py build/packages/*.deb
```
