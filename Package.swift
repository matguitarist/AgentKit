// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentKit",
    // Mac only: a Unix socket between the app and its own binary run as a command.
    platforms: [.macOS(.v14)],
    products: [
        // The command line, its help, the MCP server, and the socket. No SwiftUI.
        .library(name: "AgentKit", targets: ["AgentKit"]),
    ],
    targets: [
        .target(name: "AgentKit"),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit"]),
    ]
)
