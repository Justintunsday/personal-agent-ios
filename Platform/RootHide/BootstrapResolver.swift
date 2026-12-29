import Foundation
import PersonalAgentContracts
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct ResolvedBootstrap: Sendable, Equatable {
    public let type: BootstrapType
    public let rootPath: String?
    public let resolutionSource: String
    public let debianArchitecture: String

    public init(type: BootstrapType, rootPath: String?, resolutionSource: String, debianArchitecture: String) {
        self.type = type
        self.rootPath = rootPath
        self.resolutionSource = resolutionSource
        self.debianArchitecture = debianArchitecture
    }
}

public enum PathValidationError: Error, Sendable, Equatable {
    case noBootstrapRoot
    case emptyRelativePath
    case traversalAttempt(String)
    case symlinkEscapesBoundary(String)
    case untrustedExecutable(String)
}

/// Dynamic RootHide and Rootless environment path resolver (Spec §7.2).
/// Strictly avoids hardcoding `/var/jb` in business logic and validates resolved paths
/// against traversal and symlink escape attacks.
public struct BootstrapResolver: Sendable {
    public let environment: [String: String]
    public let executablePath: String
    public let fileManagerPaths: @Sendable (String) -> Bool

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executablePath: String = CommandLine.arguments.first ?? "",
        fileManagerPaths: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        self.environment = environment
        self.executablePath = executablePath
        self.fileManagerPaths = fileManagerPaths
    }

    public func resolve() -> ResolvedBootstrap {
        // 1. Explicit launcher/test bootstrap override (must be absolute and clean)
        if let configured = environment["PERSONAL_AGENT_BOOTSTRAP_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           configured.hasPrefix("/"),
           !configured.contains("..") {
            let cleaned = stripTrailingSlashes(configured)
            let inferredType: BootstrapType = detectType(fromPath: cleaned)
            let arch = inferredType == .rootHide ? "iphoneos-arm64e" : (inferredType == .rootless ? "iphoneos-arm64" : hostDebianArch())
            return ResolvedBootstrap(type: inferredType, rootPath: cleaned, resolutionSource: "env:PERSONAL_AGENT_BOOTSTRAP_ROOT", debianArchitecture: arch)
        }

        // 2. RootHide libroot dynamic symbol resolution (mirrors owngoal-dev/codex codex.launcher.c)
        #if os(iOS)
        if let librootPath = resolveViaLibroot() {
            let cleaned = stripTrailingSlashes(librootPath)
            let type = detectType(fromPath: cleaned)
            let arch = type == .rootHide ? "iphoneos-arm64e" : "iphoneos-arm64"
            return ResolvedBootstrap(type: type, rootPath: cleaned, resolutionSource: "dlopen:libroot_get_jbroot_prefix", debianArchitecture: arch)
        }
        #endif

        // 2b. RootHide official per-Mach-O-directory `.jbroot` symlink contract (mirrors owngoal-dev/codex)
        if let symlinkRoot = resolveSiblingJBRootSymlink(for: executablePath) {
            return ResolvedBootstrap(
                type: .rootHide,
                rootPath: symlinkRoot,
                resolutionSource: "symlink:.jbroot",
                debianArchitecture: "iphoneos-arm64e"
            )
        }

        // 3. Executable ancestor inspection for randomized RootHide `.jbroot-<hex>` container layout
        if let ancestor = findRootHideAncestor(for: executablePath) {
            return ResolvedBootstrap(
                type: .rootHide,
                rootPath: ancestor,
                resolutionSource: "executable_ancestor:.jbroot",
                debianArchitecture: "iphoneos-arm64e"
            )
        }

        // 4. Scan RootHide randomized application bundle marker on iOS if running inside app container
        #if os(iOS)
        if let discovered = discoverRootHideContainer() {
            return ResolvedBootstrap(
                type: .rootHide,
                rootPath: discovered,
                resolutionSource: "container_scan:.jbroot",
                debianArchitecture: "iphoneos-arm64e"
            )
        }
        #endif

        // 5. Fallback check for legacy Rootless environment (only when verified on disk)
        let rootlessCandidate = "/var/jb"
        if fileManagerPaths(rootlessCandidate + "/usr/bin") || fileManagerPaths(rootlessCandidate + "/.installed_dopamine") {
            return ResolvedBootstrap(
                type: .rootless,
                rootPath: rootlessCandidate,
                resolutionSource: "probe:rootless_prefix",
                debianArchitecture: "iphoneos-arm64"
            )
        }

        #if os(iOS)
        return ResolvedBootstrap(
            type: .unjailbroken,
            rootPath: nil,
            resolutionSource: "none_detected",
            debianArchitecture: "iphoneos-arm64"
        )
        #else
        return ResolvedBootstrap(
            type: .hostSimulation,
            rootPath: nil,
            resolutionSource: "host_environment",
            debianArchitecture: hostDebianArch()
        )
        #endif
    }

    /// Safely resolves a relative path inside a trusted root directory, rejecting `..` and symlink escapes.
    public static func resolveTrustedPath(root: String, relativePath: String, mustExist: Bool = false) throws -> String {
        let trimmedRoot = stripTrailingSlashes(root)
        guard trimmedRoot.hasPrefix("/"), !trimmedRoot.isEmpty else {
            throw PathValidationError.noBootstrapRoot
        }
        let cleanedRel = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedRel.isEmpty else {
            throw PathValidationError.emptyRelativePath
        }
        if cleanedRel.hasPrefix("/") || cleanedRel.contains("\0") {
            throw PathValidationError.traversalAttempt(cleanedRel)
        }
        let components = cleanedRel.split(separator: "/").map(String.init)
        if components.contains("..") || components.contains(".") {
            throw PathValidationError.traversalAttempt(cleanedRel)
        }

        let rootURL = URL(fileURLWithPath: trimmedRoot).standardizedFileURL
        let resolvedRoot = rootURL.resolvingSymlinksInPath().path
        let candidateURL = rootURL.appendingPathComponent(cleanedRel).standardizedFileURL

        guard candidateURL.path == rootURL.path || candidateURL.path.hasPrefix(rootURL.path + "/") else {
            throw PathValidationError.traversalAttempt(cleanedRel)
        }

        if FileManager.default.fileExists(atPath: candidateURL.path) {
            let realCandidate = candidateURL.resolvingSymlinksInPath().path
            guard realCandidate == resolvedRoot || realCandidate.hasPrefix(resolvedRoot + "/") else {
                throw PathValidationError.symlinkEscapesBoundary(realCandidate)
            }
            return realCandidate
        } else if mustExist {
            throw PathValidationError.untrustedExecutable(candidateURL.path)
        }

        // Even when target doesn't exist yet, verify existing parent doesn't escape via symlink
        var parent = candidateURL.deletingLastPathComponent()
        while parent.path.count > rootURL.path.count && !FileManager.default.fileExists(atPath: parent.path) {
            parent = parent.deletingLastPathComponent()
        }
        let realParent = parent.resolvingSymlinksInPath().path
        guard realParent == resolvedRoot || realParent.hasPrefix(resolvedRoot + "/") else {
            throw PathValidationError.symlinkEscapesBoundary(realParent)
        }

        return candidateURL.path
    }

    public func detectType(fromPath path: String) -> BootstrapType {
        if path.contains(".jbroot-") {
            return .rootHide
        }
        if path == "/var/jb" || path.hasSuffix("/var/jb") {
            return .rootless
        }
        if path.contains("roothide") {
            return .rootHide
        }
        #if os(iOS)
        return .rootHide
        #else
        return .hostSimulation
        #endif
    }

    public func resolveSiblingJBRootSymlink(for path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let dir = URL(fileURLWithPath: path).standardizedFileURL.deletingLastPathComponent()
        let marker = dir.appendingPathComponent(".jbroot")
        guard fileManagerPaths(marker.path) else { return nil }
        let resolved = marker.resolvingSymlinksInPath().path
        guard resolved.hasPrefix("/"), resolved != marker.path else { return nil }
        return stripTrailingSlashes(resolved)
    }

    public func findRootHideAncestor(for path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        let parts = standardized.split(separator: "/").map(String.init)
        for (idx, part) in parts.enumerated() {
            if part.hasPrefix(".jbroot-") && part.count > ".jbroot-".count {
                return "/" + parts[0...idx].joined(separator: "/")
            }
        }
        return nil
    }

    private func hostDebianArch() -> String {
        #if arch(arm64)
        return "linux-arm64"
        #elseif arch(x86_64)
        return "linux-amd64"
        #else
        return "unknown"
        #endif
    }

    private static func stripTrailingSlashes(_ path: String) -> String {
        var s = path
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    private func stripTrailingSlashes(_ path: String) -> String {
        Self.stripTrailingSlashes(path)
    }

    #if os(iOS)
    private func resolveViaLibroot() -> String? {
        typealias PrefixFn = @convention(c) () -> UnsafePointer<CChar>?
        let candidates = [
            "@executable_path/../lib/libroot.dylib",
            "@executable_path/../../usr/lib/libroot.dylib",
            "libroot.dylib"
        ]
        for candidate in candidates {
            guard let handle = dlopen(candidate, RTLD_NOW | RTLD_LOCAL) else { continue }
            defer { dlclose(handle) }
            if let sym = dlsym(handle, "libroot_get_jbroot_prefix") {
                let fn = unsafeBitCast(sym, to: PrefixFn.self)
                if let ptr = fn() {
                    let value = String(cString: ptr)
                    if value.hasPrefix("/") {
                        return value
                    }
                }
            }
        }
        return nil
    }

    private func discoverRootHideContainer() -> String? {
        let base = "/var/containers/Bundle/Application"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: base) else {
            return nil
        }
        for entry in entries where entry.hasPrefix(".jbroot-") {
            let full = base + "/" + entry
            if FileManager.default.fileExists(atPath: full + "/usr") {
                return full
            }
        }
        return nil
    }
    #endif
}
