import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
import PersonalAgentAdapters
import PersonalAgentCore
import PersonalAgentIPC
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `agent-execd` — Restricted non-root device tool execution broker (Spec §6.1, §6.2, §17.7).
/// Refuses to run as root by default and only executes allowlisted tools carrying valid HMAC single-use permits.
@main
struct ExecutionBrokerMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let stateDir = resolveStateDirectory(args: args)
        let allowRootDiagnostic = args.contains("--allow-root-diagnostic")

        if geteuid() == 0 && !allowRootDiagnostic {
            FileHandle.standardError.write(Data("ERROR: agent-execd refuses to run as root (Spec §6.2). Run as mobile (UID 501).\n".utf8))
            exit(1)
        }

        do {
            let generationID = optionValue("--generation-id", in: args) ?? DeviceIdentityProvider.newDaemonGenerationID()
            let identityProvider = DeviceIdentityProvider()
            let deviceID = identityProvider.stableDeviceID(stateDirectory: stateDir)
            let healthChecker = RuntimeHealthChecker()
            let snapshot = healthChecker.captureSnapshot(
                daemonGenerationID: generationID,
                ipcTransport: "protected_unix_domain_socket",
                ipcHealthy: true
            )

            let dbPath = stateDir.appendingPathComponent("personal-agent.sqlite").path
            let store = try SQLiteStore(databasePath: dbPath)
            let registry = CapabilityRegistry(environment: snapshot)
            let isFixtureMode = args.contains("--fixture-mode")
            if isFixtureMode {
                for (op, sub, mutates, risk) in [
                    ("settings.get", "brightness", false, RiskLevel.p0ReadOnly),
                    ("settings.set", "brightness", true, RiskLevel.p1Reversible)
                ] {
                    await registry.upsert(CapabilityRecord(
                        key: CapabilityKey(
                            operation: op,
                            subSetting: sub,
                            backend: .controlAPI,
                            osBuild: snapshot.iosBuild,
                            deviceKind: snapshot.deviceKind,
                            executionIdentity: "uid:\(snapshot.executionUID)",
                            componentVersion: "fixture-0.2",
                            artifactVersion: "isolated-fixture"
                        ),
                        summary: "Isolated fixture \(op)(\(sub))",
                        mutatesState: mutates,
                        defaultRiskLevel: risk,
                        flags: CapabilityFlags(
                            implemented: true,
                            buildCompatible: true,
                            runtimeReady: true,
                            authorized: !mutates,
                            deviceVerified: false,
                            available: true,
                            degraded: true,
                            unsupported: false
                        ),
                        verificationStatus: .fixtureTested,
                        reason: "isolated_fixture_mode_only",
                        diagnosticOnly: true
                    ))
                }
            }
            let permitKey = try IPCAuthenticator.loadOrCreateSharedSecret(in: stateDir, filename: "permit.secret")
            let ipcSecret = try IPCAuthenticator.loadOrCreateSharedSecret(in: stateDir, filename: "execd-ipc.secret")

            let policyEngine = PolicyEngine(
                deviceID: deviceID,
                daemonGenerationID: generationID,
                permitSigningKey: permitKey,
                store: store
            )
            let iosctlPath = optionValue("--iosctl-path", in: args)
                ?? snapshot.components.first(where: { $0.name == "iosctl" })?.path
            let locality: ExecutionLocality = isFixtureMode ? .fixtureIsolated : .localDevice
            let broker = ExecutionBrokerEngine(
                policyEngine: policyEngine,
                capabilityRegistry: registry,
                appleAdapter: AppleFrameworksAdapter(healthChecker: healthChecker, daemonGenerationID: generationID),
                controlAdapter: ControlAPIAdapter(
                    iosctlPath: iosctlPath,
                    executionLocality: locality,
                    verificationOverride: isFixtureMode ? .fixtureTested : nil
                ),
                store: store
            )

            let socketPath = optionValue("--socket", in: args)
                ?? stateDir.appendingPathComponent("run/agent-execd.sock").path
            let auth = IPCAuthenticator(sharedSecret: ipcSecret, daemonGenerationID: generationID)
            let server = UnixDomainSocketIPCServer(
                socketPath: socketPath,
                authenticator: auth,
                handler: AgentIPCRouter.makeBrokerHandler(broker: broker)
            )
            try server.start()

            if args.contains("--smoke") {
                print("agent-execd smoke OK socket=\(socketPath) uid=\(geteuid()) generation=\(generationID)")
                server.stop()
                return
            }

            print("agent-execd listening on \(socketPath) (uid=\(geteuid()), gen=\(generationID))")
            fflush(nil)

            while true {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
        } catch {
            FileHandle.standardError.write(Data("agent-execd fatal error: \(error)\n".utf8))
            exit(2)
        }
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
