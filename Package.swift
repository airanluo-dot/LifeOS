// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LifeOS",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "LifeCore", targets: ["LifeCore"]),
        .library(name: "LifeAgent", targets: ["LifeAgent"]),
        .library(name: "LifeExtensions", targets: ["LifeExtensions"]),
        .executable(name: "lifeos", targets: ["LifeTool"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "LifeCore", dependencies: ["CSQLite"], exclude: ["AGENTS.md"], resources: [.copy("Fixtures")], linkerSettings: [.linkedLibrary("crypto", .when(platforms: [.linux]))]),
        .target(name: "LifeAgent", dependencies: ["LifeCore"], exclude: ["AGENTS.md"]),
        .target(name: "LifeExtensions", dependencies: ["LifeCore"], exclude: ["AGENTS.md"]),
        .executableTarget(name: "LifeTool", dependencies: ["LifeCore", "LifeAgent", "LifeExtensions"]),
        .target(name: "LifeWorkspace", dependencies: ["LifeCore", "LifeAgent", "LifeExtensions"], path: "App/Model"),
        .testTarget(name: "LifeWorkspaceTests", dependencies: ["LifeWorkspace", "LifeCore", "LifeAgent", "LifeExtensions"]),
        .testTarget(name: "LifeCoreTests", dependencies: ["LifeCore"]),
        .testTarget(name: "LifeAgentTests", dependencies: ["LifeAgent", "LifeCore"]),
        .testTarget(name: "LifeExtensionsTests", dependencies: ["LifeExtensions", "LifeAgent", "LifeCore"])
    ]
)
