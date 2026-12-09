// swift-tools-version: 6.2
import PackageDescription

let strictSettings: [SwiftSetting] = [
    .unsafeFlags(["-warnings-as-errors"])
]

let package = Package(
    name: "StreamLoom",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "StreamLoomCore", targets: ["StreamLoomCore"]),
        .executable(name: "StreamLoom", targets: ["StreamLoom"]),
        .executable(name: "streamloom-cli", targets: ["streamloom-cli"])
    ],
    targets: [
        .target(name: "StreamLoomCore", swiftSettings: strictSettings),
        .executableTarget(name: "StreamLoom", dependencies: ["StreamLoomCore"], swiftSettings: strictSettings),
        .executableTarget(name: "streamloom-cli", dependencies: ["StreamLoomCore"], swiftSettings: strictSettings),
        .testTarget(name: "StreamLoomCoreTests", dependencies: ["StreamLoomCore"], swiftSettings: strictSettings)
    ],
    swiftLanguageModes: [.v6]
)
