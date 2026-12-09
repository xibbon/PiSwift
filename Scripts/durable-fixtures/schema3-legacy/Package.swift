// swift-tools-version: 6.2
import PackageDescription

// The driver extracts these targets from the Swift revision used for v1.7.0.
let package = Package(
    name: "Schema2Proof",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "PiSwiftTelemetry"),
        .target(name: "PiSwiftChord", dependencies: ["PiSwiftTelemetry"]),
        .target(name: "PiSwiftDurable", dependencies: ["PiSwiftChord"]),
        .executableTarget(name: "Schema2Proof", dependencies: ["PiSwiftDurable", "PiSwiftChord"]),
    ]
)
