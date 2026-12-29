# AGENTS.md — Personal Agent for iOS

This repository (`personal-agent-ios`) implements the system-level Personal AI Agent architecture for jailbroken iPhone (primary target: **RootHide / iOS 26.6.2 / vPhone / `iphoneos-arm64e`**; secondary compatibility: iOS 16.1.1 Rootless).

## Non-Negotiable Engineering Rules

1. **Independent Lifecycle**: Never mutate, overwrite, or bulk-copy `dots-bridge-client`, `ios-control-bridge`, `iOSRemoteBridge`, `opencode-ios`, `nodejs26-ios`, or `owngoal-dev/codex`. Integrate through versioned contracts and adapters.
2. **Honest Verification Statuses**: Strictly separate `PLANNED`, `IMPLEMENTED`, `BUILD_PASSED`, `HOST_TESTED`, `FIXTURE_TESTED`, `VPHONE_VERIFIED`, `DEVICE_VERIFIED`, `PARTIAL`, `UNAVAILABLE`, and `FAILED`. Never claim `VPHONE_VERIFIED` or `DEVICE_VERIFIED` from host builds, simulator runs, or fixture tests.
3. **No Keyword-to-Execution Shortcuts**: L0 deterministic code MUST NEVER trigger system writes from raw natural language keyword matching. All system actions require structured decision output, local policy evaluation, capability validation, and readback verification.
4. **No Heavy Agent Default**: Ordinary chat and simple system actions MUST NOT start OpenCode, Codex, or route through `dots-bridge` / Dot.
5. **Least Privilege & Zero Root Shell**:
   - `agentd` runs non-root (UID 501 / `mobile`).
   - `agent-execd` runs non-root by default with strict tool allowlist and structured parameter validation.
   - Never expose arbitrary root shell, arbitrary command execution, or dynamic code loading (`P3` forbidden).
   - Never bypass lock screen, biometrics, payment authentication, or system security boundaries.
6. **Single Reply Ownership**: Every user request has exactly one final response owner managed by `ReplyCoordinator`. Deduplicate with `clientMessageID` and transactional database constraints.
7. **Privacy & Outbound Data Control**: Enforce local privacy checks and explicit provider/category authorization before sending any user content or device data to external models. Never log secrets, Bearer tokens, pairing keys, or raw private content.
8. **RootHide Path Discipline**: Never hardcode `/var/jb` in business logic. Resolve bootstrap roots dynamically via `PlatformRuntime` (`libroot_get_jbroot_prefix`, `jbroot`, executable ancestor, or explicit RootHide manifest).
9. **Build & Test Discipline**: Every phase must provide reproducible build instructions, real command outputs, test reports, and explicit device verification gaps when target hardware/vPhone is absent.
