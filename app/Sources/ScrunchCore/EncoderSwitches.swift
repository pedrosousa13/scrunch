import ScrunchDecoderProtocol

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

/// Every encoder choice the engine gets (#198); see `ScrunchDecoderProtocol.EncoderSwitches`.
public typealias EncoderSwitches = ScrunchDecoderProtocol.EncoderSwitches

extension Settings {
    /// The encoder switches the engine gets in `build`. A switch the build hides
    /// (`BuildConfiguration.showsEncoderTestSwitches`) gives the default, off, whatever is stored;
    /// Own PNG quantizer and "Shrink HDR images" always show, so their stored values apply in
    /// every build.
    public func encoderSwitches(in build: BuildConfiguration = .current) -> EncoderSwitches {
        let shown = build.showsEncoderTestSwitches
        return EncoderSwitches(
            shrinkHDR: shrinkHDRImages,
            pureRustJPEG: shown && pureRustJPEG,
            pureRustPNG: shown && pureRustPNGCompression,
            ownPNGQuantizer: ownPNGQuantizer,
            pureRustWebP: shown && pureRustWebP
        )
    }
}
