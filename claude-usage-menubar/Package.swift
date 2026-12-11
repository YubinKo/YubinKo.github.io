// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "ClaudeUsage",
    platforms: [.macOS(.v12)],
    targets: [.executableTarget(name: "ClaudeUsage", path: "Sources/ClaudeUsage")]
)
