// swift-tools-version: 6.4
import PackageDescription

let strict: [SwiftSetting] = [
    .treatAllWarnings(as: .error),
    .strictMemorySafety(),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "xpc-integration",
    platforms: [.macOS(.v27)],
    dependencies: [.package(path: "../..")],
    targets: [
        .target(name: "IntegrationAPI", dependencies: [.product(name: "StoicXPC", package: "stoic"), .product(name: "Stoic", package: "stoic")],
                swiftSettings: strict),
        .executableTarget(name: "IntegrationService", dependencies: ["IntegrationAPI", .product(name: "StoicXPC", package: "stoic"), .product(name: "Stoic", package: "stoic")],
                          swiftSettings: strict),
        .executableTarget(name: "IntegrationApp", dependencies: ["IntegrationAPI", .product(name: "StoicXPC", package: "stoic"), .product(name: "Stoic", package: "stoic")],
                          swiftSettings: strict),
    ]
)
