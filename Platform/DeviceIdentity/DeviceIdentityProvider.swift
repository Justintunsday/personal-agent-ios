import Foundation
import PersonalAgentContracts
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct SystemVersionInfo: Sendable, Equatable {
    public let productName: String
    public let productVersion: String
    public let productBuildVersion: String

    public init(productName: String, productVersion: String, productBuildVersion: String) {
        self.productName = productName
        self.productVersion = productVersion
        self.productBuildVersion = productBuildVersion
    }
}

/// Reads actual OS version, Build, hardware model, execution UID, and generates per-launch daemon generation tokens (Spec §7.1, §17.7).
public struct DeviceIdentityProvider: Sendable {
    public static let defaultSystemVersionPlist = "/System/Library/CoreServices/SystemVersion.plist"

    private let systemVersionPlistPath: String
    private let environment: [String: String]

    public init(
        systemVersionPlistPath: String = DeviceIdentityProvider.defaultSystemVersionPlist,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.systemVersionPlistPath = systemVersionPlistPath
        self.environment = environment
    }

    public func readSystemVersion() -> SystemVersionInfo? {
        guard FileManager.default.fileExists(atPath: systemVersionPlistPath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: systemVersionPlistPath)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = plist["ProductName"] as? String,
              let version = plist["ProductVersion"] as? String,
              let build = plist["ProductBuildVersion"] as? String else {
            return nil
        }
        return SystemVersionInfo(productName: name, productVersion: version, productBuildVersion: build)
    }

    public func readHardwareModel() -> String {
        if let override = environment["PERSONAL_AGENT_HARDWARE_MODEL"], !override.isEmpty {
            return override
        }
        #if canImport(Darwin)
        var size: Int = 0
        if sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 1 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("hw.machine", &buffer, &size, nil, 0) == 0 {
                return String(cString: buffer)
            }
        }
        #endif
        var info = utsname()
        if uname(&info) == 0 {
            let machineSize = MemoryLayout.size(ofValue: info.machine)
            let machine = withUnsafePointer(to: &info.machine) {
                $0.withMemoryRebound(to: CChar.self, capacity: machineSize) {
                    String(cString: $0)
                }
            }
            if !machine.isEmpty {
                return machine
            }
        }
        return "unknown"
    }

    public func executionUID() -> UInt32 {
        UInt32(geteuid())
    }

    public func executionUsername() -> String {
        if let pw = getpwuid(geteuid()), let namePtr = pw.pointee.pw_name {
            return String(cString: namePtr)
        }
        return "uid_\(geteuid())"
    }

    public func detectDeviceKind(hardwareModel: String, systemVersion: SystemVersionInfo?) -> DeviceKind {
        if let explicit = environment["PERSONAL_AGENT_DEVICE_KIND"], let kind = DeviceKind(rawValue: explicit) {
            return kind
        }
        #if targetEnvironment(simulator)
        return .iosSimulator
        #elseif os(iOS)
        let lower = hardwareModel.lowercased()
        if lower.contains("vphone") || lower.contains("virtual") || lower.contains("vresearch") {
            return .vphone
        }
        if let name = systemVersion?.productName, ["iPhone OS", "iOS", "iPadOS"].contains(name) {
            return .physicalIPhone
        }
        return .unknown
        #elseif os(macOS)
        return .macOSHost
        #elseif os(Linux)
        return .linuxHost
        #else
        return .unknown
        #endif
    }

    /// Generates a fresh cryptographic generation ID per daemon launch so restarting invalidates old permits/sessions (Spec §6.4, §17.7).
    public static func newDaemonGenerationID() -> String {
        "gen_" + CryptoUtilities.randomHex(byteCount: 16)
    }

    /// Derives a stable, privacy-safe device fingerprint for local binding (never raw UDID/serial sent externally).
    public func stableDeviceID(stateDirectory: URL) -> String {
        let idFile = stateDirectory.appendingPathComponent("device_identity.id")
        if let existing = try? String(contentsOf: idFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            return existing
        }
        let generated = "dev_" + CryptoUtilities.randomHex(byteCount: 16)
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try? generated.write(to: idFile, atomically: true, encoding: .utf8)
        return generated
    }
}
