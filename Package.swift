// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Conductor",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Conductor", targets: ["ConductorApp"]),
        .executable(name: "conductorctl", targets: ["ConductorCLI"])
    ],
    dependencies: [
        .package(url: "https://github.com/mgriebling/SwiftMath.git", exact: "1.8.1")
    ],
    targets: [
        .target(name: "ConductorCore", resources: [.copy("MobileWeb")]),
        .target(name: "ConductorKit", dependencies: ["ConductorCore", .product(name: "SwiftMath", package: "SwiftMath")]),
        .executableTarget(name: "ConductorApp", dependencies: ["ConductorKit", "ConductorCore"]),
        .executableTarget(name: "ConductorCLI", dependencies: ["ConductorCore"]),
        .testTarget(name: "ConductorCoreTests", dependencies: ["ConductorCore"]),
        .testTarget(name: "ConductorKitTests", dependencies: ["ConductorKit", "ConductorCore"])
    ]
)
