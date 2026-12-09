// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "McpConformance",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../..")],
    targets: [
        .executableTarget(
            name: "pi-mcp-conformance-client",
            dependencies: [
                .product(name: "PiSwiftAI", package: "PiSwift"),
                .product(name: "PiSwiftCodingAgent", package: "PiSwift"),
                .product(name: "PiSwiftMCP", package: "PiSwift"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
