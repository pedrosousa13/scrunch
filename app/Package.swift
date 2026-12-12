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
        // The local interface other processes shrink files through (#141): the scrunch command
        // and the MCP server (#146), and other apps (docs/local-interface.md).
        .library(name: "ScrunchServiceProtocol", targets: ["ScrunchServiceProtocol"]),
        .library(name: "ScrunchCommandLine", targets: ["ScrunchCommandLine"]),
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
        .target(name: "ScrunchServiceProtocol", dependencies: ["ScrunchDecoderProtocol"]),
        .target(name: "ScrunchCommandLine", dependencies: ["ScrunchServiceProtocol"]),
        .target(name: "ScrunchCore", dependencies: ["ScrunchDecoderProtocol", "ScrunchServiceProtocol"]),
        .testTarget(
            name: "ScrunchCoreTests",
            dependencies: [
                "ScrunchCore", "ScrunchDecoderProtocol", "ScrunchDecoderService", "ScrunchEngine", "ScrunchServiceProtocol",
                "ScrunchCommandLine",
            ],
            resources: [.copy("Fixtures")]
        ),
    ]
)
