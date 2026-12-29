// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Todobar",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/vapor/postgres-nio.git", exact: "1.33.3"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-collections.git", "1.1.0"..<"1.4.0"),
    ],
    targets: [
        .target(
            name: "TodoCore",
            dependencies: [
                .product(name: "PostgresNIO", package: "postgres-nio"),
                .product(name: "Logging", package: "swift-log"),
            ]),
        .executableTarget(
            name: "Todobar",
            dependencies: ["TodoCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]),
        .testTarget(name: "TodoCoreTests", dependencies: ["TodoCore"]),
        .testTarget(
            name: "TodobarTests",
            dependencies: [
                "Todobar", "TodoCore",
                .product(name: "PostgresNIO", package: "postgres-nio"),
                .product(name: "Logging", package: "swift-log"),
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]),
    ]
)
