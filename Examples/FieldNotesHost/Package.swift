// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FieldNotesExample",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "fieldnotes-host", targets: ["FieldNotesHost"])],
    dependencies: [.package(name: "LifeOS", path: "../..")],
    targets: [
        .executableTarget(name: "FieldNotesHost", dependencies: [
            .product(name: "LifeCore", package: "LifeOS"),
            .product(name: "LifeExtensions", package: "LifeOS"),
            .product(name: "LifeAgent", package: "LifeOS")
        ])
    ]
)
