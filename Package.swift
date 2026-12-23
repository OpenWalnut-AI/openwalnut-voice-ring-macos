// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "OpenWalnutVoiceRing",
    platforms: [.macOS(.v12)],
    products: [.library(name: "VoiceRing", targets: ["VoiceRing"]),
               .executable(name: "ring-demo", targets: ["Demo"])],
    targets: [
        .binaryTarget(name: "VoiceRingCore", path: "VoiceRingCore.xcframework"),
        .target(name: "VoiceRing", dependencies: ["VoiceRingCore"]),
        .executableTarget(name: "Demo", dependencies: ["VoiceRing"]),
        .testTarget(name: "VoiceRingTests", dependencies: ["VoiceRing"])
    ])
