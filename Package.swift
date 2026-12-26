// swift-tools-version: 6.2
import PackageDescription

let modules = ["TodoModel", "SyncEngine", "TodoDocument", "RemindersBridge", "LANSync", "AppFeatures"]
let package = Package(
    name: "TodosSync",
    platforms: [.macOS(.v15)],
    products: modules.map { .library(name: $0, targets: [$0]) },
    dependencies: [
        .package(url: "https://github.com/krzyzanowskim/OpenSSL.git", exact: "3.6.5000"),
        .package(url: "https://github.com/automerge/automerge-swift", .upToNextMinor(from: "0.7.0")),
        .package(url: "https://github.com/automerge/automerge-repo-swift", exact: "0.3.2"),
        .package(url: "https://github.com/pointfreeco/swift-composable-architecture", .upToNextMinor(from: "1.27.0")),
        .package(url: "https://github.com/outfoxx/PotentCodables", from: "3.1.0"),
        .package(url: "https://github.com/apple/swift-certificates", from: "1.6.0")
    ],
    targets: [
        .target(name: "TodoModel", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "SyncEngine", dependencies: ["TodoModel"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "TodoDocument", dependencies: ["TodoModel", .product(name: "Automerge", package: "automerge-swift")], swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "RemindersBridge", dependencies: ["SyncEngine", "TodoDocument"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "LANSync", dependencies: [
            "OpenSSL", "TodoDocument", .product(name: "AutomergeRepo", package: "automerge-repo-swift"),
            .product(name: "PotentCodables", package: "PotentCodables"),
            .product(name: "X509", package: "swift-certificates")
        ], swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "AppFeatures", dependencies: [
            "TodoModel", "RemindersBridge", "LANSync", .product(name: "ComposableArchitecture", package: "swift-composable-architecture")
        ], swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "todos-sync-host", dependencies: ["LANSync", "TodoDocument"])
    ] + modules.dropFirst().map { .testTarget(name: $0 + "Tests", dependencies: [.byName(name: $0)], resources: $0 == "LANSync" ? [.copy("Fixtures")] : []) },
    swiftLanguageModes: [.v5]
)
