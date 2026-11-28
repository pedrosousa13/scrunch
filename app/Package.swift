// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ScrunchCore",
    platforms: [.macOS("26.0")],
    products: [
        // The app links ScrunchCore only, never the engine: untrusted bytes are decoded in the
        // decoder helper (ScrunchDecoderService), in its own sandboxed process.
        .library(name: "ScrunchCore", targets: ["ScrunchCore"]),
        .library(name: "ScrunchDecoderProtocol", targets: ["ScrunchDecoderProtocol"]),
        .library(name: "ScrunchDecoderService", targets: ["ScrunchDecoderService"]),
        .library(name: "ScrunchEngine", targets: ["ScrunchEngine"]),
    ],
    targets: [
        // Built by scripts/build-engine.sh; not committed.
        .binaryTarget(name: "ScrunchEngineFFI", path: "Frameworks/ScrunchEngineFFI.xcframework"),
        .target(
            name: "ScrunchEngine",
            dependencies: ["ScrunchEngineFFI"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            // jpegli, inside the engine, is C++.
            linkerSettings: [.linkedLibrary("c++")]
        ),
        .target(name: "ScrunchDecoderProtocol"),
        .target(name: "ScrunchDecoderService", dependencies: ["ScrunchDecoderProtocol", "ScrunchEngine"]),
        .target(name: "ScrunchCore", dependencies: ["ScrunchDecoderProtocol"]),
        .testTarget(
            name: "ScrunchCoreTests",
            dependencies: ["ScrunchCore", "ScrunchDecoderProtocol", "ScrunchDecoderService", "ScrunchEngine"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
