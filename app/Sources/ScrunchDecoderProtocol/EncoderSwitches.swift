/// Every encoder choice the engine gets, as one value (#198): the Debug encoder test switches
/// (#211) plus the user's "Shrink HDR images" setting (#171). `Settings` makes it once per run
/// (`Settings.encoderSwitches(in:)`, #211), and every layer down to the engine passes it on
/// whole. Over XPC it travels as one `bitmask`. Each request reads the fields it needs: see
/// `Engine` for which. The defaults are the settings' own defaults.
public struct EncoderSwitches: Equatable, Sendable {
    /// "Shrink HDR images" (#171): an HDR JPEG is shrunk and stays HDR. Off, it only has the
    /// metadata the policy removes blanked in place, as before #171.
    public var shrinkHDR: Bool
    /// "Pure-Rust JPEG encoder" (#186): JPEGs come from zenjpeg instead of jpegli and mozjpeg.
    public var pureRustJPEG: Bool
    /// "Pure-Rust PNG compression" (#183): oxipng deflates with zenflate instead of libdeflate.
    public var pureRustPNG: Bool
    /// "Own PNG quantizer" (#184): lossy PNG palettes come from the engine's own quantizer
    /// instead of libimagequant.
    public var ownPNGQuantizer: Bool
    /// "Pure-Rust WebP encoder" (#185): lossy WebP comes from zenwebp instead of libwebp.
    public var pureRustWebP: Bool

    public init(
        shrinkHDR: Bool = true, pureRustJPEG: Bool = false, pureRustPNG: Bool = false, ownPNGQuantizer: Bool = false,
        pureRustWebP: Bool = false
    ) {
        self.shrinkHDR = shrinkHDR
        self.pureRustJPEG = pureRustJPEG
        self.pureRustPNG = pureRustPNG
        self.ownPNGQuantizer = ownPNGQuantizer
        self.pureRustWebP = pureRustWebP
    }

    /// Each field's bit in `bitmask`. A new field takes the next bit.
    private static var bits: [(WritableKeyPath<EncoderSwitches, Bool>, Int)] {
        [
            (\.shrinkHDR, 1 << 0), (\.pureRustJPEG, 1 << 1), (\.pureRustPNG, 1 << 2), (\.ownPNGQuantizer, 1 << 3),
            (\.pureRustWebP, 1 << 4),
        ]
    }

    /// Every field, in bit order: a test goes over each without naming them.
    public static var allFields: [WritableKeyPath<EncoderSwitches, Bool>] { bits.map(\.0) }

    /// The switches as one number, for XPC: a field's bit is set when it is on.
    public var bitmask: Int {
        Self.bits.reduce(0) { mask, bit in self[keyPath: bit.0] ? mask | bit.1 : mask }
    }

    /// The switches from a `bitmask`. A bit that no field has is ignored.
    public init(bitmask: Int) {
        self.init()
        for (field, bit) in Self.bits { self[keyPath: field] = bitmask & bit != 0 }
    }
}
