// swift-tools-version: 6.0
import PackageDescription

#if os(Linux)
let sqliteTargets: [Target] = [
    .systemLibrary(
        name: "CSQLite",
        path: "CSQLite"
    )
]
let sqliteDeps: [Target.Dependency] = ["CSQLite"]
#else
let sqliteTargets: [Target] = []
let sqliteDeps: [Target.Dependency] = []
#endif

let package = Package(
    name: "PersonalAgentIOS",
    platforms: [
        .iOS(.v16),
        .macOS(.v14)
    ],
    products: [
        .library(name: "PersonalAgentContracts", targets: ["PersonalAgentContracts"]),
        .library(name: "PersonalAgentPlatform", targets: ["PersonalAgentPlatform"]),
        .library(name: "PersonalAgentAdapters", targets: ["PersonalAgentAdapters"]),
        .library(name: "PersonalAgentCore", targets: ["PersonalAgentCore"]),
        .library(name: "PersonalAgentIPC", targets: ["PersonalAgentIPC"]),
        .library(name: "PersonalAgentNotifications", targets: ["PersonalAgentNotifications"]),
        .library(name: "PersonalAgentMarkdown", targets: ["PersonalAgentMarkdown"]),
        .library(name: "PersonalAgentWidgetShared", targets: ["PersonalAgentWidgetShared"]),
        .executable(name: "agentd", targets: ["agentd"]),
        .executable(name: "agent-execd", targets: ["agent-execd"])
    ],
    targets: sqliteTargets + [
        .target(
            name: "PersonalAgentContracts",
            path: "Contracts"
        ),
        .target(
            name: "PersonalAgentPlatform",
            dependencies: ["PersonalAgentContracts"],
            path: "Platform"
        ),
        .target(
            name: "PersonalAgentAdapters",
            dependencies: ["PersonalAgentContracts", "PersonalAgentPlatform"],
            path: "Adapters"
        ),
        .target(
            name: "PersonalAgentCore",
            dependencies: ["PersonalAgentContracts", "PersonalAgentPlatform", "PersonalAgentAdapters"] + sqliteDeps,
            path: "AgentCore"
        ),
        .target(
            name: "PersonalAgentIPC",
            dependencies: ["PersonalAgentContracts", "PersonalAgentPlatform", "PersonalAgentCore"],
            path: "Services/IPC"
        ),
        .target(
            name: "PersonalAgentNotifications",
            dependencies: ["PersonalAgentContracts"],
            path: "Services/NotificationService"
        ),
        .target(
            name: "PersonalAgentMarkdown",
            path: "App/MarkdownCore"
        ),
        .target(
            name: "PersonalAgentWidgetShared",
            dependencies: ["PersonalAgentContracts"],
            path: "App/WidgetShared"
        ),
        .executableTarget(
            name: "agent-execd",
            dependencies: [
                "PersonalAgentContracts",
                "PersonalAgentPlatform",
                "PersonalAgentAdapters",
                "PersonalAgentCore",
                "PersonalAgentIPC"
            ],
            path: "Services/ExecutionBroker"
        ),
        .executableTarget(
            name: "agentd",
            dependencies: [
                "PersonalAgentContracts",
                "PersonalAgentPlatform",
                "PersonalAgentAdapters",
                "PersonalAgentCore",
                "PersonalAgentIPC",
                "PersonalAgentNotifications"
            ],
            path: "Services/AgentDaemon"
        ),
        .testTarget(
            name: "PersonalAgentUnitTests",
            dependencies: [
                "PersonalAgentContracts",
                "PersonalAgentPlatform",
                "PersonalAgentAdapters",
                "PersonalAgentCore",
                "PersonalAgentIPC",
                "PersonalAgentNotifications",
                "PersonalAgentMarkdown",
                "PersonalAgentWidgetShared"
            ],
            path: "Tests/Unit"
        ),
        .testTarget(
            name: "PersonalAgentIntegrationTests",
            dependencies: [
                "PersonalAgentContracts",
                "PersonalAgentPlatform",
                "PersonalAgentAdapters",
                "PersonalAgentCore",
                "PersonalAgentIPC"
            ],
            path: "Tests/Integration"
        ),
        .testTarget(
            name: "PersonalAgentSecurityTests",
            dependencies: [
                "PersonalAgentContracts",
                "PersonalAgentPlatform",
                "PersonalAgentAdapters",
                "PersonalAgentCore",
                "PersonalAgentIPC"
            ],
            path: "Tests/Security"
        ),
        .testTarget(
            name: "PersonalAgentSemanticsTests",
            dependencies: [
                "PersonalAgentContracts",
                "PersonalAgentCore"
            ],
            path: "Tests/Semantics"
        ),
        .testTarget(
            name: "PersonalAgentRecoveryTests",
            dependencies: [
                "PersonalAgentContracts",
                "PersonalAgentPlatform",
                "PersonalAgentCore",
                "PersonalAgentIPC"
            ],
            path: "Tests/Recovery"
        ),
        .testTarget(
            name: "PersonalAgentDeviceFixtureTests",
            dependencies: [
                "PersonalAgentContracts",
                "PersonalAgentPlatform",
                "PersonalAgentAdapters",
                "PersonalAgentCore",
                "PersonalAgentIPC"
            ],
            path: "Tests/Device"
        )
    ]
)
