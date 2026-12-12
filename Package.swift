// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let strictConcurrencySettings: [SwiftSetting] = [
    .unsafeFlags(["-strict-concurrency=complete"]),
]

let package = Package(
    name: "PiSwift",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "PiSwift",
            targets: ["PiSwift"]
        ),
        .library(name: "PiSwiftCodemodeDiscovery", targets: ["PiSwiftCodemodeDiscovery"]),
        .library(name: "PiSwiftCodemodeRuntime", targets: ["PiSwiftCodemodeRuntime"]),
        .library(name: "PiSwiftDurable", targets: ["PiSwiftDurable"]),
        .library(name: "PiSwiftDurableJSC", targets: ["PiSwiftDurableJSC"]),
        .library(name: "PiSwiftDurableTesting", targets: ["PiSwiftDurableTesting"]),
        .library(name: "PiSwiftCodingAgentDurable", targets: ["PiSwiftCodingAgentDurable"]),
        .library(name: "PiSwiftTelemetry", targets: ["PiSwiftTelemetry"]),
        .library(
            name: "PiSwiftChord",
            targets: ["PiSwiftChord"]
        ),
        .library(name: "PiSwiftSchema", targets: ["PiSwiftSchema"]),
        .library(
            name: "PiSwiftAI",
            targets: ["PiSwiftAI"]
        ),
        .library(
            name: "PiSwiftAgent",
            targets: ["PiSwiftAgent"]
        ),
        .library(
            name: "PiSwiftCodingAgent",
            targets: ["PiSwiftCodingAgent"]
        ),
        .library(
            name: "PiSwiftSyntaxHighlight",
            targets: ["PiSwiftSyntaxHighlight"]
        ),
        .library(
            name: "PiMCPAdapter",
            targets: ["PiMCPAdapter"]
        ),
        .library(
            name: "PiSwiftMCP",
            targets: ["PiSwiftMCP"]
        ),
        .library(
            name: "PiExtensionSDK",
            type: .dynamic,
            targets: ["PiExtensionSDK"]
        ),
        .library(
            name: "PiReviewExtension",
            targets: ["PiReviewExtension"]
        ),
        .library(
            name: "PiCodexImageGen",
            targets: ["PiCodexImageGen"]
        ),
        .library(
            name: "PiCodexImageGenDurable",
            targets: ["PiCodexImageGenDurable"]
        ),
        .executable(
            name: "pi-ai",
            targets: ["PiSwiftAICLI"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/MacPaw/OpenAI.git", revision: "4ed3ea99ff9dfd2a760509ddb31020f4b153ef93"),
        .package(url: "https://github.com/jamesrochabrun/SwiftAnthropic.git", revision: "4f9e21b94e491138003903ff6c14ab4f04b6ba6c"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.4.0"),
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "PiSwift",
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftDurable",
            dependencies: ["PiSwiftAI", "PiSwiftChord", "PiSwiftIgnore", "PiSwiftCodemodeDiscovery"],
            exclude: ["README.md"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftIgnore",
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftDurableJSC",
            dependencies: ["PiSwiftDurable", "PiSwiftCodemodeRuntime", "PiSwiftChord"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftDurableTesting",
            dependencies: ["PiSwiftDurable", "PiSwiftChord"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftCodingAgentDurable",
            dependencies: ["PiSwiftCodingAgent", "PiSwiftDurable", "PiSwiftDurableJSC", "PiSwiftChord", "PiSwiftAI", "PiSwiftAgent"],
            exclude: ["README.md"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftTelemetry",
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftSchema",
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftChord",
            dependencies: ["PiSwiftTelemetry"],
            path: "Sources/PiSwiftChord",
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftAI",
            dependencies: [
                "PiSwiftSchema",
                "PiSwiftTelemetry",
                .product(name: "OpenAI", package: "OpenAI"),
                .product(name: "SwiftAnthropic", package: "SwiftAnthropic"),
            ],
            resources: [
                .process("Resources")
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftAgent",
            dependencies: ["PiSwiftAI"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftCodemodeDiscovery",
            dependencies: ["PiSwiftAI"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftCodemodeRuntime",
            dependencies: ["PiSwiftAI", "PiSwiftCodemodeDiscovery"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftCodingAgent",
            dependencies: [
                "PiSwiftAI",
                "PiSwiftAgent",
                "PiSwiftMCP",
                "PiSwiftCodemodeDiscovery",
                "PiSwiftCodemodeRuntime",
                "PiSwiftIgnore",
            ],
            resources: [
                .process("Resources")
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftMCP",
            dependencies: ["PiSwiftAI", "PiSwiftSchema"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiMCPAdapter",
            dependencies: [
                "PiSwiftMCP",
                "PiSwiftCodingAgent",
                "PiSwiftAI",
                "PiSwiftAgent",
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiExtensionSDK",
            dependencies: [
                "PiSwiftAI",
                "PiSwiftAgent",
                "PiSwiftCodingAgent",
                "PiSwiftMCP",
                "PiSwiftSchema",
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiReviewExtension",
            dependencies: [
                "PiSwiftAI",
                "PiSwiftAgent",
                "PiSwiftCodingAgent",
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiCodexImageGen",
            dependencies: [
                "PiSwiftAI",
                "PiSwiftAgent",
                "PiSwiftCodingAgent",
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiCodexImageGenDurable",
            dependencies: [
                "PiCodexImageGen",
                "PiSwiftAI",
                "PiSwiftAgent",
                "PiSwiftChord",
                "PiSwiftCodingAgent",
                "PiSwiftDurable",
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "PiSwiftSyntaxHighlight",
            swiftSettings: strictConcurrencySettings
        ),
        .executableTarget(
            name: "PiSwiftAICLI",
            dependencies: [
                "PiSwiftAI",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftDurableTests",
            dependencies: ["PiSwiftCodemodeDiscovery", "PiSwiftDurable", "PiSwiftDurableTesting", "PiSwiftChord", "PiSwiftAI"],
            resources: [.copy("Fixtures")],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftDurableJSCTests",
            dependencies: ["PiSwiftDurableJSC", "PiSwiftCodemodeRuntime", "PiSwiftDurable", "PiSwiftDurableTesting", "PiSwiftChord", "PiSwiftAI"],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftCodemodeDiscoveryTests",
            dependencies: ["PiSwiftCodemodeDiscovery", "PiSwiftAI", "PiSwiftCodingAgent", "PiSwiftDurable"],
            resources: [.copy("Fixtures")],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftCodemodeRuntimeTests",
            dependencies: ["PiSwiftCodemodeRuntime", "PiSwiftAI"],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftCodingAgentDurableTests",
            dependencies: ["PiSwiftCodingAgentDurable", "PiSwiftCodingAgent", "PiSwiftDurable", "PiSwiftDurableTesting", "PiSwiftCodemodeRuntime"],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftTelemetryTests",
            dependencies: ["PiSwiftTelemetry", "PiSwiftAI", "PiSwiftCodingAgent"],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftChordTests",
            dependencies: ["PiSwiftChord"],
            resources: [.copy("Fixtures")],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftSchemaTests",
            dependencies: ["PiSwiftSchema"],
            resources: [.copy("Fixtures")],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftAITests",
            dependencies: ["PiSwiftAI", "TestEnvironmentSupport"],
            resources: [
                .process("Resources")
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftAgentTests",
            dependencies: ["PiSwiftAgent"],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftSyntaxHighlightTests",
            dependencies: ["PiSwiftSyntaxHighlight"],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftCodingAgentTests",
            dependencies: [
                "PiSwiftCodingAgent",
                "PiSwiftCodemodeRuntime",
                "PiSwiftAI",
                "PiSwiftAgent",
                "TestEnvironmentSupport",
            ],
            resources: [
                .copy("fixtures"),
                .process("Resources")
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftMCPTests",
            dependencies: ["PiSwiftMCP", "PiSwiftAI", "PiSwiftSchema"],
            resources: [.copy("fixtures")],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiMCPAdapterTests",
            dependencies: [
                "PiMCPAdapter",
                "PiSwiftCodingAgent",
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiReviewExtensionTests",
            dependencies: [
                "PiReviewExtension",
                "PiSwiftCodingAgent",
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiCodexImageGenTests",
            dependencies: [
                "PiCodexImageGen",
                "PiCodexImageGenDurable",
                "PiSwiftCodingAgent",
                "PiSwiftChord",
                "PiSwiftDurable",
                "PiSwiftDurableTesting",
            ],
            swiftSettings: strictConcurrencySettings
        ),
        .testTarget(
            name: "PiSwiftTests",
            dependencies: ["PiSwift"],
            swiftSettings: strictConcurrencySettings
        ),
        .target(
            name: "TestEnvironmentSupport",
            path: "Tests/Support",
            swiftSettings: strictConcurrencySettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
