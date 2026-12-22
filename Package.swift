// swift-tools-version: 6.0
import PackageDescription

let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "Stabilize",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StabCore", targets: ["StabCore"]),
        .executable(name: "stab", targets: ["stab"]),
        .executable(name: "StabilizeApp", targets: ["StabilizeApp"]),
    ],
    targets: [
        .target(name: "StabCore", swiftSettings: swift5),
        .executableTarget(name: "stab", dependencies: ["StabCore"], swiftSettings: swift5),
        // AVKit must be linked explicitly: SwiftUI's VideoPlayer aborts at launch without it.
        .executableTarget(name: "StabilizeApp", dependencies: ["StabCore"], swiftSettings: swift5,
                          linkerSettings: [.linkedFramework("AVKit")]),
        .testTarget(name: "StabCoreTests", dependencies: ["StabCore"], swiftSettings: swift5),
    ]
)
