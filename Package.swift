// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "HanTask",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "HanTaskCore", targets: ["HanTaskCore"]),
        .executable(name: "hantaskd", targets: ["hantaskd"]),
        .executable(name: "hantask", targets: ["hantask"]),
        .executable(name: "HanTaskApp", targets: ["HanTaskApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
    ],
    targets: [
        .target(
            name: "HanTaskCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .executableTarget(
            name: "hantaskd",
            dependencies: ["HanTaskCore"]
        ),
        .executableTarget(
            name: "hantask",
            dependencies: [
                "HanTaskCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "HanTaskApp",
            dependencies: ["HanTaskCore"]
        ),
        .testTarget(
            name: "HanTaskCoreTests",
            dependencies: ["HanTaskCore"]
        ),
    ]
)
