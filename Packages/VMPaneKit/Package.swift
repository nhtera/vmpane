// swift-tools-version:6.1
// VMPaneKit: all VMPane logic that is under test. Xcode targets keep only entry points, windows and views.

import PackageDescription

let package = Package(
    name: "VMPaneKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "VMPaneCore", targets: ["VMPaneCore"]),
        .library(name: "VMPaneControl", targets: ["VMPaneControl"]),
        .library(name: "VMPaneVZ", targets: ["VMPaneVZ"]),
        .library(name: "VMPaneQEMU", targets: ["VMPaneQEMU"]),
        .library(name: "VMPaneHost", targets: ["VMPaneHost"]),
        .library(name: "VMPaneMCP", targets: ["VMPaneMCP"]),
        .library(name: "VMPaneUI", targets: ["VMPaneUI"]),
    ],
    dependencies: [.package(path: "../VMPaneRemote")],
    targets: [
        // Bundle, config, storage, snapshots, backend protocol, policy, audit, launch coordination.
        .target(name: "VMPaneCore"),
        // JSON-RPC over Unix sockets, control methods, peer identity, CLI client logic, agent frame codec.
        .target(name: "VMPaneControl", dependencies: ["VMPaneCore"]),
        // Virtualization.framework backend.
        .target(name: "VMPaneVZ", dependencies: ["VMPaneCore"]),
        // QEMU child-process backend.
        .target(name: "VMPaneQEMU", dependencies: ["VMPaneCore"], resources: [.copy("Sandbox")]),
        // Helper-process logic: agent connection, install, networking, import, integrations.
        .target(
            name: "VMPaneHost", dependencies: ["VMPaneCore", "VMPaneControl", "VMPaneVZ", "VMPaneQEMU"],
            resources: [.copy("Install/Resources")]),
        // MCP server: tool registry, stdio transport, client config.
        .target(name: "VMPaneMCP", dependencies: ["VMPaneCore", "VMPaneControl"]),
        // The Mac's side of the iPhone app: paired iPhones, and the server they connect to.
        .target(name: "VMPaneGateway", dependencies: ["VMPaneCore", .product(name: "VMPaneRemote", package: "VMPaneRemote")]),
        // Shared SwiftUI views and app/helper view models.
        .target(
            name: "VMPaneUI",
            dependencies: [
                "VMPaneCore", "VMPaneControl", "VMPaneHost", "VMPaneGateway", .product(name: "VMPaneRemote", package: "VMPaneRemote"),
            ]),

        .testTarget(name: "VMPaneCoreTests", dependencies: ["VMPaneCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "VMPaneControlTests", dependencies: ["VMPaneControl"]),
        .testTarget(name: "VMPaneVZTests", dependencies: ["VMPaneVZ"]),
        .testTarget(name: "VMPaneQEMUTests", dependencies: ["VMPaneQEMU"], exclude: ["Golden", "Fixtures"]),
        .testTarget(name: "VMPaneHostTests", dependencies: ["VMPaneHost"], exclude: ["Install/Golden", "Fixtures"]),
        .testTarget(name: "VMPaneMCPTests", dependencies: ["VMPaneMCP"]),
        .testTarget(
            name: "VMPaneGatewayTests",
            dependencies: ["VMPaneGateway", .product(name: "VMPaneRemote", package: "VMPaneRemote")]),
        .testTarget(name: "VMPaneUIModelTests", dependencies: ["VMPaneUI", .product(name: "VMPaneRemote", package: "VMPaneRemote")]),
    ],
    swiftLanguageModes: [.v6]
)
