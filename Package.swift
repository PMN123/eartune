// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EarTune",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "EarTune", targets: ["EarTune"]),
    ],
    targets: [
        // Everything that isn't UI: profile model, DSP, CoreAudio tap, test signals.
        .target(
            name: "EarTuneCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
            ]
        ),
        .executableTarget(
            name: "EarTune",
            dependencies: ["EarTuneCore"]
        ),
        .testTarget(
            name: "EarTuneCoreTests",
            dependencies: ["EarTuneCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
