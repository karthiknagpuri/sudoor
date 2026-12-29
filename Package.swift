// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "agentbar",
    platforms: [.macOS(.v13)],
    dependencies: [
        // Real VT100/xterm emulator for the Workspace window's embedded terminal.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.2.0"),
    ],
    targets: [
        .target(name: "AgentbarCore", path: "Sources/AgentbarCore"),
        // The Dynamic Island prompt at the notch (approve/deny helper).
        .executableTarget(name: "IslandPrompt", dependencies: ["AgentbarCore"], path: "Sources/IslandPrompt"),
        // The menu bar agent (alien icon, pending list, counter, login item).
        .executableTarget(name: "Agentbar", dependencies: ["AgentbarCore", .product(name: "SwiftTerm", package: "SwiftTerm")], path: "Sources/Agentbar"),
        .testTarget(name: "AgentbarCoreTests", dependencies: ["AgentbarCore"], path: "Tests/AgentbarCoreTests"),
    ]
)
