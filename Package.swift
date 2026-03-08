// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "tmux-focus",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "tmux-focus",
            path: "Sources",
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
    ]
)
