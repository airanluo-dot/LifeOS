// swift-tools-version: 6.0
import PackageDescription

// Exercise the same NSView and Quartz drawing code used by the Xcode app on Mac.
// Portable runners only compile the view-independent workspace and geometry.
private let workspace: Target = {
    let dependencies: [Target.Dependency] = ["LifeCore", "LifeAgent", "LifeExtensions"]
    #if os(macOS)
    return .target(name: "LifeWorkspace", dependencies: dependencies, path: "App", exclude: [
        "AGENTS.md", "Assets.xcassets", "LifeOSApp.swift", "Views", "en.lproj", "zh-Hans.lproj",
        "Platform/Files.swift", "Platform/LibraryCommands.swift", "Platform/MediaReader.swift",
        "Platform/PDFReader.swift", "Platform/TextReader.swift"
    ], sources: ["Model", "Platform"])
    #else
    return .target(name: "LifeWorkspace", dependencies: dependencies, path: "App/Model")
    #endif
}()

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
        .systemLibrary(name: "CZlib", pkgConfig: "zlib", providers: [.apt(["zlib1g-dev"])]),
        .target(name: "LifeCore", dependencies: ["CSQLite"], exclude: ["AGENTS.md"], resources: [.copy("Fixtures")], linkerSettings: [.linkedLibrary("crypto", .when(platforms: [.linux]))]),
        .target(name: "LifeAgent", dependencies: ["LifeCore", "CZlib"], exclude: ["AGENTS.md"]),
        .target(name: "LifeExtensions", dependencies: ["LifeCore"], exclude: ["AGENTS.md"]),
        .executableTarget(name: "LifeTool", dependencies: ["LifeCore", "LifeAgent", "LifeExtensions"]),
        workspace,
        .testTarget(name: "LifeWorkspaceTests", dependencies: ["LifeWorkspace", "LifeCore", "LifeAgent", "LifeExtensions"]),
        .testTarget(name: "LifeCoreTests", dependencies: ["LifeCore"]),
        .testTarget(name: "LifeAgentTests", dependencies: ["LifeAgent", "LifeCore"]),
        .testTarget(name: "LifeExtensionsTests", dependencies: ["LifeExtensions", "LifeAgent", "LifeCore"])
    ]
)
