// swift-tools-version: 6.4
import Foundation
import PackageDescription

let stoic = URL(fileURLWithPath: Context.packageDirectory).deletingLastPathComponent().lastPathComponent.lowercased()
let package = Package(
    name: "StoicBenchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [.package(path: "..")],
    targets: [
        .executableTarget(
            name: "StoicBenchmarks",
            dependencies: [.product(name: "Stoic", package: stoic), .product(name: "StoicFuzzy", package: stoic)],
            swiftSettings: [.treatAllWarnings(as: .error), .enableUpcomingFeature("NonisolatedNonsendingByDefault")]
        ),
    ]
)
