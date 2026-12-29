// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LifeOSControlExample",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "study-host", targets: ["StudyHost"])],
    dependencies: [.package(name: "LifeOS", path: "../..")],
    targets: [
        .executableTarget(name: "StudyHost", dependencies: [
            .product(name: "LifeCore", package: "LifeOS"),
            .product(name: "LifeAgent", package: "LifeOS")
        ])
    ]
)
