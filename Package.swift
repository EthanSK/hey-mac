// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "HelloChat",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/EthanSK/soundpost.git", revision: "9147fb902a235e114e7976103a68014d8f199b3f"),
                   .package(path: "Sources/CodexVoiceChangeDetector"),
                   .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.4", traits: []),
                   .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1")],
    targets: [.executableTarget(name: "HelloChat", dependencies: ["CodexVoiceChangeDetector", .product(name: "SoundpostClient", package: "soundpost"), .product(name: "FluidAudio", package: "FluidAudio"),
                                                                  .product(name: "Sparkle", package: "Sparkle")],
        path: "Sources", exclude: ["CodexVoiceChangeDetector"],
        linkerSettings: [.linkedLibrary("sqlite3"), .linkedLibrary("bsm"), .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"),
                         .linkedFramework("CoreAudio"), .linkedFramework("AVFoundation"), .linkedFramework("SwiftUI"),
                         .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
              .testTarget(name: "AgentControlIntegrationTests", dependencies: ["HelloChat", .product(name: "SoundpostClient", package: "soundpost")], path: "Tests/AgentControlIntegration")],
    swiftLanguageModes: [.v5]
)
