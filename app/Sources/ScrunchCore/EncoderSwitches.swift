/// The build the app runs as: Debug ("Scrunch Debug", #7) or Release.
public enum BuildConfiguration: Sendable {
    case debug
    case release

    /// This build's configuration.
    public static var current: BuildConfiguration {
        #if DEBUG
        .debug
        #else
        .release
        #endif
    }

    /// Whether Settings > Advanced shows the encoder test switches whose encoder does not yet
    /// match the default on both size and time (#211): Pure-Rust JPEG encoder, Pure-Rust PNG
    /// compression and Pure-Rust WebP encoder. Only Debug shows them, for benchmarks and tests.
    public var showsEncoderTestSwitches: Bool { self == .debug }
}

/// What the engine gets for each encoder test switch (#211).
public struct EncoderSwitches: Equatable, Sendable {
    public var pureRustJPEG: Bool
    public var pureRustPNG: Bool
    public var ownPNGQuantizer: Bool
    public var pureRustWebP: Bool

    public init(pureRustJPEG: Bool, pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustWebP: Bool) {
        self.pureRustJPEG = pureRustJPEG
        self.pureRustPNG = pureRustPNG
        self.ownPNGQuantizer = ownPNGQuantizer
        self.pureRustWebP = pureRustWebP
    }
}

extension Settings {
    /// The encoder switches the engine gets in `build`. A switch the build hides
    /// (`BuildConfiguration.showsEncoderTestSwitches`) gives the default, off, whatever is stored;
    /// Own PNG quantizer always shows, so its stored value applies in every build.
    public func encoderSwitches(in build: BuildConfiguration = .current) -> EncoderSwitches {
        let shown = build.showsEncoderTestSwitches
        return EncoderSwitches(
            pureRustJPEG: shown && pureRustJPEG,
            pureRustPNG: shown && pureRustPNGCompression,
            ownPNGQuantizer: ownPNGQuantizer,
            pureRustWebP: shown && pureRustWebP
        )
    }
}
