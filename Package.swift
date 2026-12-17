// swift-tools-version: 6.4
import CompilerPluginSupport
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

let lintTrait: Set<String> = ["Lint"]
let lintDefine: SwiftSetting = .define("STOIC_LINT", .when(traits: lintTrait))
let swiftSyntax: [Target.Dependency] = [
    .product(name: "SwiftSyntax", package: "swift-syntax", condition: .when(traits: lintTrait)),
    .product(name: "SwiftParser", package: "swift-syntax", condition: .when(traits: lintTrait)),
]

let cryptoTrait: Set<String> = ["Crypto"]
let cryptoDefine: SwiftSetting = .define("STOIC_CRYPTO", .when(traits: cryptoTrait))
let crypto: [Target.Dependency] = [
    .product(name: "Crypto", package: "swift-crypto", condition: .when(traits: cryptoTrait))
]

let attestationTrait: Set<String> = ["Attestation"]
let attestationDefine: SwiftSetting = .define("STOIC_ATTESTATION", .when(traits: attestationTrait))
let attestation: [Target.Dependency] = [
    .product(name: "Crypto", package: "swift-crypto", condition: .when(traits: attestationTrait)),
    .product(name: "X509", package: "swift-certificates", condition: .when(traits: attestationTrait)),
    .product(name: "SwiftASN1", package: "swift-asn1", condition: .when(traits: attestationTrait)),
]

let macrosTrait: Set<String> = ["Macros"]
let macrosDefine: SwiftSetting = .define("STOIC_MACROS", .when(traits: macrosTrait))
let macroSyntax: [Target.Dependency] = [
    .product(name: "SwiftSyntax", package: "swift-syntax", condition: .when(traits: macrosTrait)),
    .product(name: "SwiftSyntaxMacros", package: "swift-syntax", condition: .when(traits: macrosTrait)),
    .product(name: "SwiftSyntaxBuilder", package: "swift-syntax", condition: .when(traits: macrosTrait)),
    .product(name: "SwiftDiagnostics", package: "swift-syntax", condition: .when(traits: macrosTrait)),
    .product(name: "SwiftParser", package: "swift-syntax", condition: .when(traits: macrosTrait)),
    .product(name: "SwiftCompilerPlugin", package: "swift-syntax", condition: .when(traits: macrosTrait)),
]
let macroTestSupport: [Target.Dependency] = [
    .product(name: "SwiftSyntaxMacrosGenericTestSupport", package: "swift-syntax", condition: .when(traits: macrosTrait)),
    .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax", condition: .when(traits: macrosTrait)),
]

let macroTargets: [Target] = [
    .macro(name: "StoicMacrosPlugin", dependencies: macroSyntax, swiftSettings: strict + [macrosDefine]),
    .target(
        name: "StoicMacros", dependencies: ["StoicSchema", "StoicMacrosPlugin"],
        swiftSettings: strict + [macrosDefine]),
    .testTarget(
        name: "StoicMacrosTests",
        dependencies: ["StoicMacrosPlugin"] + macroSyntax + macroTestSupport,
        swiftSettings: strict + [macrosDefine]),
    .testTarget(
        name: "StoicMacrosUsageTests",
        dependencies: ["StoicMacros", "StoicSchema", "StoicSchemaTesting", "StoicJSON", "Stoic", "StoicTesting"],
        swiftSettings: strict + [macrosDefine]),
]

let package = Package(
    name: "stoic",
    platforms: [
        .macOS(.v27),
        .iOS(.v27),
        .tvOS(.v27),
        .watchOS(.v27),
        .visionOS(.v27),
    ],
    products: [
        .library(name: "Stoic", targets: ["Stoic"]),
        .library(name: "StoicTesting", targets: ["StoicTesting"]),
        .library(name: "StoicAppKit", targets: ["StoicAppKit"]),
        .library(name: "StoicFoundation", targets: ["StoicFoundation"]),
        .library(name: "StoicApple", targets: ["StoicApple"]),
        .library(name: "StoicUIKit", targets: ["StoicUIKit"]),
        .library(name: "StoicObservability", targets: ["StoicObservability"]),
        .library(name: "StoicJSON", targets: ["StoicJSON"]),
        .library(name: "StoicSchema", targets: ["StoicSchema"]),
        .library(name: "StoicSchemaTesting", targets: ["StoicSchemaTesting"]),
        .library(name: "StoicMacros", targets: ["StoicMacros"]),
        .library(name: "StoicStore", targets: ["StoicStore"]),
        .library(name: "StoicSettings", targets: ["StoicSettings"]),
        .library(name: "StoicSealed", targets: ["StoicSealed"]),
        .library(name: "StoicSealedKeychain", targets: ["StoicSealedKeychain"]),
        .library(name: "StoicHTTP", targets: ["StoicHTTP"]),
        .library(name: "StoicDownloads", targets: ["StoicDownloads"]),
        .library(name: "StoicTime", targets: ["StoicTime"]),
        .library(name: "StoicFuzzy", targets: ["StoicFuzzy"]),
        .library(name: "StoicLive", targets: ["StoicLive"]),
        .library(name: "StoicXPC", targets: ["StoicXPC"]),
        .library(name: "StoicProcess", targets: ["StoicProcess"]),
        .library(name: "StoicAttestedHTTP", targets: ["StoicAttestedHTTP"]),
        .library(name: "StoicAttestation", targets: ["StoicAttestation"]),
        .executable(name: "stoic-lint", targets: ["stoic-lint"]),
        .plugin(name: "StoicLint", targets: ["StoicLint"]),
    ],
    traits: [
        .trait(
            name: "Lint",
            description: "Build the StoicLint plugin and its stoic-lint tool. Pulls in swift-syntax, which is fetched only when this trait is enabled."
        ),
        .trait(
            name: "Macros",
            description: "Build the StoicMacros product (@Schema, @Refined). Pulls in swift-syntax, which is fetched only when this trait is enabled."
        ),
        .trait(
            name: "Crypto",
            description: "Build the libraries that use swift-crypto (StoicSealed, StoicDownloads). Pulls in swift-crypto, which is fetched only when this trait is enabled."
        ),
        .trait(
            name: "Attestation",
            description: "Build StoicAttestation, the App Attest verifier. Pulls in swift-certificates, and swift-crypto through Crypto, which are fetched only when this trait is enabled.",
            enabledTraits: ["Crypto"]
        ),
        .trait(name: "Logging", description: "Send Stoic's events to swift-log (StoicObservability). Fetches swift-log only when enabled."),
        .trait(name: "Metrics", description: "Count Stoic's events with swift-metrics (StoicObservability). Fetches swift-metrics only when enabled."),
        .default(enabledTraits: []),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax", from: "604.0.0"),
        .package(url: "https://github.com/apple/swift-crypto", "4.5.1"..<"6.0.0"),
        .package(url: "https://github.com/apple/swift-certificates", from: "1.21.0"),
        // 1.3.1 fixes CVE-2025-0343, a crash on malformed DER; the App Attest
        // verifier parses a client's DER.
        .package(url: "https://github.com/apple/swift-asn1", from: "1.3.1"),
        .package(url: "https://github.com/apple/swift-log", from: "1.16.0"),
        .package(url: "https://github.com/apple/swift-metrics", from: "2.12.0"),
    ],
    targets: [
        .target(name: "Stoic", swiftSettings: strict),
        .target(name: "StoicTesting", dependencies: ["Stoic"], swiftSettings: strict),
        .target(name: "StoicJSON", swiftSettings: strict),
        .target(name: "StoicFuzzy", swiftSettings: strict),
        .testTarget(name: "StoicFuzzyTests", dependencies: ["StoicFuzzy", "StoicTesting"], swiftSettings: strict),
        .testTarget(name: "StoicJSONTests", dependencies: ["StoicJSON", "StoicTesting"], swiftSettings: strict),
        .target(name: "StoicSchema", dependencies: ["StoicJSON"], swiftSettings: strict),
        .target(name: "StoicSchemaTesting", dependencies: ["StoicSchema", "StoicJSON"], swiftSettings: strict),
        .testTarget(
            name: "StoicSchemaTests", dependencies: ["StoicSchema", "StoicSchemaTesting", "StoicJSON", "StoicTesting"],
            exclude: ["Compatibility"], swiftSettings: strict),
        .testTarget(name: "StoicTests", dependencies: ["Stoic", "StoicTesting"], swiftSettings: strict),
        .target(name: "StoicAppKit", dependencies: ["Stoic"], swiftSettings: strict),
        .testTarget(name: "StoicAppKitTests", dependencies: ["StoicAppKit", "Stoic", "StoicTesting"], swiftSettings: strict),
        .target(name: "StoicFoundation", dependencies: ["Stoic"], swiftSettings: strict),
        .testTarget(
            name: "StoicFoundationTests", dependencies: ["StoicFoundation", "Stoic", "StoicTesting"],
            resources: [.copy("Resources/Stoic.strings")], swiftSettings: strict),
        .target(name: "StoicApple", dependencies: ["Stoic", "StoicFoundation"], swiftSettings: strict),
        .testTarget(
            name: "StoicAppleTests", dependencies: ["StoicApple", "Stoic", "StoicTesting"],
            exclude: ["Compatibility"], swiftSettings: strict),
        .target(name: "StoicUIKit", dependencies: ["Stoic"], swiftSettings: strict),
        .target(
            name: "StoicObservability",
            dependencies: [
                "Stoic",
                .product(name: "Logging", package: "swift-log", condition: .when(traits: ["Logging"])),
                .product(name: "Metrics", package: "swift-metrics", condition: .when(traits: ["Metrics"])),
            ],
            swiftSettings: strict + [
                .define("STOIC_LOGGING", .when(traits: ["Logging"])),
                .define("STOIC_METRICS", .when(traits: ["Metrics"])),
            ]
        ),
        .testTarget(
            name: "StoicObservabilityTests",
            dependencies: [
                "StoicObservability", "Stoic",
                .product(name: "Logging", package: "swift-log", condition: .when(traits: ["Logging"])),
                .product(name: "Metrics", package: "swift-metrics", condition: .when(traits: ["Metrics"])),
            ],
            swiftSettings: strict + [
                .define("STOIC_LOGGING", .when(traits: ["Logging"])),
                .define("STOIC_METRICS", .when(traits: ["Metrics"])),
            ]
        ),

        .target(name: "StoicLintCore", dependencies: swiftSyntax, swiftSettings: strict + [lintDefine]),
        .executableTarget(name: "stoic-lint", dependencies: ["StoicLintCore"], swiftSettings: strict + [lintDefine]),
        .plugin(name: "StoicLint", capability: .buildTool(), dependencies: ["stoic-lint"]),
        .testTarget(
            name: "StoicLintCoreTests",
            dependencies: ["StoicLintCore", "Stoic", "StoicTesting"] + swiftSyntax,
            swiftSettings: strict + [lintDefine]
        ),
        .target(name: "StoicStore", dependencies: ["Stoic"], swiftSettings: strict),
        .testTarget(
            name: "StoicStoreTests", dependencies: ["StoicStore", "Stoic", "StoicJSON", "StoicSchema", "StoicSchemaTesting", "StoicTesting"],
            exclude: ["Compatibility"], swiftSettings: strict),
        .target(name: "StoicSettings", dependencies: ["Stoic", "StoicSchema", "StoicStore", "StoicJSON"], swiftSettings: strict),
        .testTarget(
            name: "StoicSettingsTests",
            dependencies: ["StoicSettings", "Stoic", "StoicSchema", "StoicSchemaTesting", "StoicStore", "StoicJSON", "StoicTesting"],
            exclude: ["Compatibility"], swiftSettings: strict),
        .target(
            name: "StoicSealed",
            dependencies: ["Stoic", "StoicStore"] + crypto,
            swiftSettings: strict + [cryptoDefine]
        ),
        .testTarget(
            name: "StoicSealedTests",
            dependencies: ["StoicSealed", "Stoic", "StoicStore", "StoicTesting"] + crypto,
            swiftSettings: strict + [cryptoDefine]
        ),
        .target(
            name: "StoicSealedKeychain",
            dependencies: ["StoicSealed", "StoicApple"],
            swiftSettings: strict + [cryptoDefine]
        ),
        .testTarget(
            name: "StoicSealedKeychainTests",
            dependencies: ["StoicSealedKeychain", "StoicSealed", "StoicApple", "StoicTesting"],
            swiftSettings: strict + [cryptoDefine]
        ),
        .target(
            name: "StoicHTTP", dependencies: ["Stoic", "StoicFoundation", "StoicSchema", "StoicJSON"], swiftSettings: strict),
        .testTarget(
            name: "StoicHTTPTests",
            dependencies: ["StoicHTTP", "Stoic", "StoicSchema", "StoicJSON", "StoicTesting"],
            swiftSettings: strict),
        .target(
            name: "StoicDownloads",
            dependencies: ["Stoic", "StoicHTTP", "StoicStore"] + crypto,
            swiftSettings: strict + [cryptoDefine]
        ),
        .testTarget(
            name: "StoicDownloadsTests",
            dependencies: ["StoicDownloads", "Stoic", "StoicHTTP", "StoicStore", "StoicTesting"] + crypto,
            swiftSettings: strict + [cryptoDefine]
        ),
        .target(name: "StoicTime", dependencies: ["Stoic", "StoicSchema"], swiftSettings: strict),
        .testTarget(
            name: "StoicTimeTests", dependencies: ["StoicTime", "Stoic", "StoicSchema", "StoicSchemaTesting", "StoicTesting"],
            exclude: ["Compatibility"], swiftSettings: strict),
        .target(name: "StoicLive", dependencies: ["Stoic"], swiftSettings: strict),
        .testTarget(name: "StoicLiveTests", dependencies: ["StoicLive", "Stoic", "StoicTesting"], swiftSettings: strict),
        .target(name: "StoicXPC", dependencies: ["Stoic"], swiftSettings: strict),
        .testTarget(name: "StoicXPCTests", dependencies: ["StoicXPC", "Stoic", "StoicTesting"], swiftSettings: strict),
        .target(name: "StoicProcess", dependencies: ["Stoic"], swiftSettings: strict),
        .testTarget(name: "StoicProcessTests", dependencies: ["StoicProcess", "Stoic", "StoicTesting"], swiftSettings: strict),
        .target(name: "StoicAttestedHTTP", dependencies: ["Stoic", "StoicApple", "StoicHTTP", "StoicJSON"], swiftSettings: strict),
        .testTarget(
            name: "StoicAttestedHTTPTests",
            dependencies: ["StoicAttestedHTTP", "StoicApple", "StoicHTTP", "StoicJSON", "Stoic", "StoicTesting", "StoicAttestation"]
                + attestation,
            swiftSettings: strict + [attestationDefine]),
        .target(name: "StoicAttestation", dependencies: ["Stoic"] + attestation, swiftSettings: strict + [attestationDefine]),
        .testTarget(
            name: "StoicAttestationTests",
            dependencies: ["StoicAttestation", "Stoic", "StoicTesting"] + attestation,
            exclude: ["Vectors"],
            swiftSettings: strict + [attestationDefine]),
    ] + macroTargets
)
