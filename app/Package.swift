// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ScrunchCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "ScrunchCore", targets: ["ScrunchCore"]),
    ],
    targets: [
        // Built by scripts/build-engine.sh; not committed.
        .binaryTarget(name: "ScrunchEngineFFI", path: "Frameworks/ScrunchEngineFFI.xcframework"),
        .target(
            name: "ScrunchEngine",
            dependencies: ["ScrunchEngineFFI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(name: "ScrunchCore", dependencies: ["ScrunchEngine"]),
        .testTarget(
            name: "ScrunchCoreTests",
            dependencies: ["ScrunchCore", "ScrunchEngine"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
