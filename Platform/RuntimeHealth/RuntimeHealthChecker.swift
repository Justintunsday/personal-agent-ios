import Foundation
import PersonalAgentContracts
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Runtime health probe inspecting trusted bootstrap components, resident memory, and RootHide changes (Spec §7.1, §7.2, §23.2).
public struct RuntimeHealthChecker: Sendable {
    public let bootstrapResolver: BootstrapResolver
    public let identityProvider: DeviceIdentityProvider

    public init(
        bootstrapResolver: BootstrapResolver = BootstrapResolver(),
        identityProvider: DeviceIdentityProvider = DeviceIdentityProvider()
    ) {
        self.bootstrapResolver = bootstrapResolver
        self.identityProvider = identityProvider
    }

    public func captureSnapshot(
        daemonGenerationID: String,
        ipcTransport: String,
        ipcHealthy: Bool
    ) -> PlatformEnvironmentSnapshot {
        let resolved = bootstrapResolver.resolve()
        let sysVer = identityProvider.readSystemVersion()
        let model = identityProvider.readHardwareModel()
        let uid = identityProvider.executionUID()
        let user = identityProvider.executionUsername()
        let kind = identityProvider.detectDeviceKind(hardwareModel: model, systemVersion: sysVer)

        let iosVersion: String
        let iosBuild: String
        if let sysVer {
            iosVersion = sysVer.productVersion
            iosBuild = sysVer.productBuildVersion
        } else {
            iosVersion = ProcessInfo.processInfo.operatingSystemVersionString
            iosBuild = "host-non-ios"
        }

        let components = probeComponents(bootstrapRoot: resolved.rootPath)

        return PlatformEnvironmentSnapshot(
            bootstrapType: resolved.type,
            bootstrapRoot: resolved.rootPath,
            iosVersion: iosVersion,
            iosBuild: iosBuild,
            debianArchitecture: resolved.debianArchitecture,
            executionUID: uid,
            executionUser: user,
            isRoot: uid == 0,
            deviceKind: kind,
            hardwareModel: model,
            daemonGenerationID: daemonGenerationID,
            ipcTransport: ipcTransport,
            ipcHealthy: ipcHealthy,
            components: components,
            observedAt: Date()
        )
    }

    /// Inspects installed component binaries strictly under trusted bootstrap paths (never arbitrary user paths).
    public func probeComponents(bootstrapRoot: String?) -> [ComponentVersionInfo] {
        let targets: [(name: String, relPaths: [String], note: String)] = [
            ("iosctl", ["usr/local/bin/iosctl", "usr/bin/iosctl"], "Control API CLI (ios-control-bridge)"),
            ("python3", ["usr/bin/python3", "usr/local/bin/python3"], "Python runtime for iosctl"),
            ("node", ["usr/bin/node", "usr/local/bin/node"], "Node.js 26.13.0-2 optional runtime (never required by agentd)"),
            ("opencode", ["usr/bin/opencode", "usr/local/bin/opencode"], "OpenCode CLI 2.6.7-2 on-demand L3 executor"),
            ("codex", ["usr/bin/codex", "usr/local/bin/codex"], "Codex CLI native Rust on-demand L3 executor"),
            ("iosremotebridged", ["usr/bin/iosremotebridged", "usr/bin/iosremotebridge-opencoded"], "iOSRemoteBridge visual automation daemon"),
            ("icb-settings", ["usr/local/bin/icb-settings"], "Native settings helper"),
            ("icb-calendar", ["usr/local/bin/icb-calendar"], "Native calendar helper"),
            ("icb-reminders", ["usr/local/bin/icb-reminders"], "Native reminders helper"),
            ("icb-alarms", ["usr/local/bin/icb-alarms"], "Native alarms helper")
        ]

        var results: [ComponentVersionInfo] = []
        for target in targets {
            var foundPath: String?
            if let root = bootstrapRoot {
                for rel in target.relPaths {
                    if let safePath = try? BootstrapResolver.resolveTrustedPath(root: root, relativePath: rel, mustExist: true) {
                        foundPath = safePath
                        break
                    }
                }
            }
            results.append(
                ComponentVersionInfo(
                    name: target.name,
                    version: foundPath != nil ? "detected_unprobed" : "not_installed",
                    path: foundPath,
                    available: foundPath != nil,
                    note: target.note
                )
            )
        }
        return results
    }

    /// Reads actual process physical resident memory in bytes (Spec §23.2).
    public static func currentResidentMemoryBytes() -> UInt64? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if kerr == KERN_SUCCESS {
            return UInt64(info.phys_footprint)
        }
        return nil
        #elseif os(Linux)
        guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8) else {
            return nil
        }
        let parts = statm.split(separator: " ")
        guard parts.count >= 2, let rssPages = UInt64(parts[1]) else {
            return nil
        }
        let pageSize = UInt64(sysconf(Int32(_SC_PAGESIZE)))
        return rssPages * pageSize
        #else
        return nil
        #endif
    }
}
