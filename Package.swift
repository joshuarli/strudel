// swift-tools-version: 6.3
import PackageDescription

let swift6Settings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .strictMemorySafety(),
]

let releaseSettings: [SwiftSetting] = [
    .unsafeFlags(["-whole-module-optimization"], .when(configuration: .release)),
]

let package = Package(
    name: "strudel",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "EngineAPI", targets: ["EngineAPI"]),
        .library(name: "EngineModel", targets: ["EngineModel"]),
        .executable(name: "strudel", targets: ["EngineDaemon"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", from: "0.40.2"),
    ],
    targets: [
        .executableTarget(
            name: "EngineDaemon",
            dependencies: [
                "EngineAPI",
                "EngineModel",
                "State",
                "Runtime",
                "Images",
                "Engine",
                "Networking",
                "Volumes",
                "Build",
            ],
            path: "Sources/EngineDaemon",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "EngineAPI",
            dependencies: ["Build", "EngineModel", "StrudelSystem", "Volumes"],
            path: "Sources/EngineAPI",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "EngineModel",
            path: "Sources/EngineModel",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "Runtime",
            dependencies: [
                "EngineModel",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
            ],
            path: "Sources/Runtime",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "Images",
            dependencies: [
                "EngineModel",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
            ],
            path: "Sources/Images",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "Engine",
            dependencies: [
                "Build",
                "EngineAPI",
                "EngineModel",
                "Images",
                "Networking",
                "Runtime",
                "State",
                "Volumes",
                .product(name: "ContainerizationArchive", package: "containerization"),
            ],
            path: "Sources/Engine",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "Networking",
            dependencies: ["EngineModel"],
            path: "Sources/Networking",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "Volumes",
            dependencies: ["EngineModel"],
            path: "Sources/Volumes",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "State",
            dependencies: ["EngineModel", "Build"],
            path: "Sources/State",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "Build",
            dependencies: [
                "EngineModel",
                "StrudelSystem",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
            ],
            path: "Sources/Build",
            swiftSettings: swift6Settings + releaseSettings
        ),
        .target(
            name: "StrudelSystem",
            path: "Sources/StrudelSystem",
        ),
        .testTarget(
            name: "EngineModelTests",
            dependencies: ["EngineModel"],
            path: "Tests/EngineModelTests",
            swiftSettings: swift6Settings
        ),
        .testTarget(
            name: "EngineAPITests",
            dependencies: ["EngineAPI", "EngineModel"],
            path: "Tests/EngineAPITests",
            swiftSettings: swift6Settings
        ),
        .testTarget(
            name: "StateTests",
            dependencies: ["State", "EngineModel", "Build"],
            path: "Tests/StateTests",
            swiftSettings: swift6Settings
        ),
        .testTarget(
            name: "RuntimeTests",
            dependencies: ["Runtime", "EngineModel"],
            path: "Tests/RuntimeTests",
            swiftSettings: swift6Settings
        ),
        .testTarget(
            name: "NetworkingTests",
            dependencies: ["Networking", "EngineModel"],
            path: "Tests/NetworkingTests",
            swiftSettings: swift6Settings
        ),
        .testTarget(
            name: "VolumesTests",
            dependencies: ["Volumes", "EngineModel"],
            path: "Tests/VolumesTests",
            swiftSettings: swift6Settings
        ),
        .testTarget(
            name: "EngineTests",
            dependencies: [
                "Engine",
                "EngineAPI",
                "EngineModel",
                "Images",
                "Runtime",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
            ],
            path: "Tests/EngineTests",
            swiftSettings: swift6Settings
        ),
        .testTarget(
            name: "BuildTests",
            dependencies: ["Build", "EngineModel", "StrudelSystem"],
            path: "Tests/BuildTests",
            swiftSettings: swift6Settings
        ),
    ]
)
