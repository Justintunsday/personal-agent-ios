import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
import PersonalAgentAdapters
import PersonalAgentCore
import PersonalAgentIPC
import PersonalAgentNotifications
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `agentd` — Unified non-root Swift LaunchDaemon for Personal Agent for iOS (Spec §5.1, §6.1, §6.2, §19.1).
/// Supports:
/// - `--probe`: Phase 0 baseline platform/RootHide/SQLite/IPC/Capability diagnostic output (JSON).
/// - `--smoke`: Starts authenticated IPC server, verifies handshake + GetDiagnostics roundtrip, exits cleanly.
/// - default: Runs continuously under launchd as `mobile` (UID 501).
@main
struct AgentDaemonMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let stateDir = resolveStateDirectory(args: args)
        let isProbeOnly = args.contains("--probe")
        let allowRootDiagnostic = args.contains("--allow-root-diagnostic")

        // Spec §6.2: agentd MUST NOT run as root
        if geteuid() == 0 && !allowRootDiagnostic {
            FileHandle.standardError.write(Data("ERROR: agentd MUST NOT run as root (Spec §6.2). Configure LaunchDaemon UserName=mobile.\n".utf8))
            exit(1)
        }

        do {
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            chmod(stateDir.path, 0o700)

            let generationID = optionValue("--generation-id", in: args) ?? DeviceIdentityProvider.newDaemonGenerationID()
            let identityProvider = DeviceIdentityProvider()
            let deviceID = identityProvider.stableDeviceID(stateDirectory: stateDir)
            let healthChecker = RuntimeHealthChecker()
            let resolvedBootstrap = healthChecker.bootstrapResolver.resolve()

            // Spec §7.2: Track RootHide randomized bootstrap changes across re-jailbreaks
            let tracker = RootHideEnvironmentTracker(stateDirectory: stateDir)
            let changeReport = tracker.recordAndDetectChange(currentRoot: resolvedBootstrap.rootPath)

            let negotiator = IPCTransportNegotiator(preferredSocketDirectory: stateDir.appendingPathComponent("run"))
            let transportSelection = negotiator.selectTransport(xpcMachVerifiedOnTarget: false)

            let snapshot = healthChecker.captureSnapshot(
                daemonGenerationID: generationID,
                ipcTransport: transportSelection.rawValue,
                ipcHealthy: true
            )

            // Spec §19.1: Open SQLite WAL, migrate, recover unfinished tasks safely to Unknown
            let dbPath = stateDir.appendingPathComponent("personal-agent.sqlite").path
            let store = try SQLiteStore(databasePath: dbPath)
            let eventBus = AgentEventBus()
            let scheduler = TaskScheduler(store: store, eventBus: eventBus)
            let recoveredTasks = try await scheduler.recoverInterruptedTasksOnStartup()

            let registry = CapabilityRegistry(environment: snapshot)
            let permitKey = try IPCAuthenticator.loadOrCreateSharedSecret(in: stateDir, filename: "permit.secret")
            let ipcSecret = try IPCAuthenticator.loadOrCreateSharedSecret(in: stateDir, filename: "agentd-ipc.secret")

            let policyEngine = PolicyEngine(
                deviceID: deviceID,
                daemonGenerationID: generationID,
                permitSigningKey: permitKey,
                store: store
            )
            let replyCoordinator = ReplyCoordinator(store: store, eventBus: eventBus)
            let memoryService = MemoryService(store: store)
            let iosctlPath = snapshot.components.first(where: { $0.name == "iosctl" })?.path

            let broker: any ExecutionBrokerProtocol
            if let remoteExecdSocket = optionValue("--execd-socket", in: args) {
                let execdSecret = try IPCAuthenticator.loadOrCreateSharedSecret(in: stateDir, filename: "execd-ipc.secret")
                broker = RemoteIPCExecutionBroker(socketPath: remoteExecdSocket, sharedSecret: execdSecret, clientName: "agentd")
            } else {
                broker = ExecutionBrokerEngine(
                    policyEngine: policyEngine,
                    capabilityRegistry: registry,
                    appleAdapter: AppleFrameworksAdapter(healthChecker: healthChecker, daemonGenerationID: generationID),
                    controlAdapter: ControlAPIAdapter(iosctlPath: iosctlPath),
                    store: store
                )
            }

            let flashClient = buildConfiguredFlashClient()
            let orchestrator = AgentOrchestrator(
                store: store,
                eventBus: eventBus,
                policyEngine: policyEngine,
                capabilityRegistry: registry,
                scheduler: scheduler,
                replyCoordinator: replyCoordinator,
                memoryService: memoryService,
                brokerEngine: broker,
                healthChecker: healthChecker,
                daemonGenerationID: generationID,
                ipcTransportLabel: transportSelection.rawValue,
                flashClient: flashClient
            )

            if isProbeOnly {
                try await runPhase0Probe(
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    bootstrapChanged: changeReport.environmentChanged,
                    recoveredTasksCount: recoveredTasks.count,
                    deviceID: deviceID
                )
                return
            }

            let authenticator = IPCAuthenticator(sharedSecret: ipcSecret, daemonGenerationID: generationID)
            let server = UnixDomainSocketIPCServer(
                socketPath: negotiator.agentdSocketPath,
                authenticator: authenticator,
                handler: AgentIPCRouter.makeDaemonHandler(orchestrator: orchestrator)
            )
            try server.start()

            if args.contains("--smoke") {
                let client = UnixDomainSocketIPCClient(
                    socketPath: negotiator.agentdSocketPath,
                    clientName: "agentd-self-smoke",
                    sharedSecret: ipcSecret
                )
                let diag: DiagnosticsSnapshot = try await client.call(.getDiagnostics, payload: [String: String]())
                print("agentd smoke OK: transport=\(diag.environment.ipcTransport) journal=\(diag.sqliteJournalMode) capabilities=\(diag.capabilitiesTotal) uid=\(diag.environment.executionUID) gen=\(diag.environment.daemonGenerationID)")
                server.stop()
                return
            }

            print("agentd ready: socket=\(negotiator.agentdSocketPath) uid=\(geteuid()) bootstrap=\(snapshot.bootstrapType.rawValue) gen=\(generationID) recovered=\(recoveredTasks.count)")
            fflush(nil)

            while true {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
        } catch {
            FileHandle.standardError.write(Data("agentd fatal error: \(error)\n".utf8))
            exit(2)
        }
    }

    private static func runPhase0Probe(
        orchestrator: AgentOrchestrator,
        snapshot: PlatformEnvironmentSnapshot,
        bootstrapChanged: Bool,
        recoveredTasksCount: Int,
        deviceID: String
    ) async throws {
        let diag = await orchestrator.getDiagnostics()
        let caps = await orchestrator.getCapabilities(GetCapabilitiesRequest())

        struct Phase0ProbeReport: Codable {
            let schema: String
            let deviceID: String
            let bootstrapChangedSinceLastRun: Bool
            let recoveredInterruptedTasks: Int
            let diagnostics: DiagnosticsSnapshot
            let capabilities: [CapabilityRecord]
            let verificationBanner: String
        }

        let report = Phase0ProbeReport(
            schema: "personal-agent-ios.phase0-probe.v1",
            deviceID: deviceID,
            bootstrapChangedSinceLastRun: bootstrapChanged,
            recoveredInterruptedTasks: recoveredTasksCount,
            diagnostics: diag,
            capabilities: caps.capabilities,
            verificationBanner: snapshot.deviceKind == .vphone
                ? "VPHONE_RUNTIME_PROBE"
                : (snapshot.deviceKind == .physicalIPhone ? "PHYSICAL_DEVICE_PROBE" : "HOST_ENVIRONMENT_PROBE_NOT_DEVICE_VERIFIED")
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func buildConfiguredFlashClient() -> (any FlashModelClientProtocol)? {
        let env = ProcessInfo.processInfo.environment
        guard let baseURL = env["FLASH_BASE_URL"], !baseURL.isEmpty else {
            return nil
        }
        let providerID = env["FLASH_PROVIDER_ID"] ?? "deepseek"
        let modelID = env["FLASH_MODEL_ID"] ?? "deepseek-chat"
        let cfg = FlashProviderConfig(
            providerID: providerID,
            baseURL: baseURL,
            modelID: modelID,
            thinkingMode: .disabled
        )
        return FlashDirectHTTPClient(config: cfg)
    }

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), args.indices.contains(idx + 1) else { return nil }
        return args[idx + 1]
    }

    private static func resolveStateDirectory(args: [String]) -> URL {
        if let idx = args.firstIndex(of: "--state-dir"), args.indices.contains(idx + 1) {
            return URL(fileURLWithPath: args[idx + 1])
        }
        if let env = ProcessInfo.processInfo.environment["PERSONAL_AGENT_STATE_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        let homePath = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return URL(fileURLWithPath: homePath, isDirectory: true)
            .appendingPathComponent("Library/Application Support/PersonalAgent")
    }
}
